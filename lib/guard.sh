# shellcheck shell=bash
# Read-only coordinators, guarded builders.
#
# Coordinators (core, root, a cwd-derived orchestrator) read, plan and ask;
# they never write to a repository. Builders are solo agents: one per product,
# they write, open PRs and land them with `cel pr land`, which checks review
# of the exact head and CI. Reviewers stand outside any workspace (`other`).
#
# The guard limits the CAPABILITY, so a bad prompt - a misread request, a
# confusing inbox message, an invented instruction - produces a refusal, not
# a write.
#
# Sourced by tools/hooks/orchestrator-guard.sh (claude PreToolUse) and by the
# tests. Sources no other library but lib/renames.sh (pure data), so the hook
# stays fast and cannot be taken down by unrelated library breakage.
[ -n "${_CEL_GUARD:-}" ] && return 0
_CEL_GUARD=1
# shellcheck source=lib/renames.sh
. "${BASH_SOURCE[0]%/*}/renames.sh"

# AN OLD COMMAND NAME IS JUDGED AS THE NEW ONE. bin/cel runs `cel build-slot
# ...` as `cel box build-slot ...` and `cel pr land ...` as `cel pr land
# ...` (lib/renames.sh), so _guard_normalise rewrites the one to the other, by
# the same table, before any rule reads the command: the rules name only the
# new words, and an old spelling is allowed or refused exactly as the command
# it runs. Longest rows first (three words, then two, then one), and one
# rewrite per command (`t` ends the script for that line).
_GUARD_RENAMES_SED=""
for _guard_n in 3 2 1; do
  for _guard_e in "${CEL_RENAMES[@]}"; do
    _guard_w="${_guard_e%%=*}"; _guard_w="${_guard_w//[^ ]/}"
    [ "$(( ${#_guard_w} + 1 ))" = "$_guard_n" ] || continue
    _GUARD_RENAMES_SED+="s#^cel ${_guard_e%%=*}( |\$)#cel ${_guard_e#*=}\\1#"$'\n'"t"$'\n'
  done
done
unset _guard_e _guard_n _guard_w

# Which role a process is playing, from where it is standing. The SAME
# derivation the Rust inbox (cel-inbox) uses for mail identity, duplicated
# on purpose: the guard must not import inbox state to decide whether to
# block a command.
#   the core dir                  core         (coordinates; orchestrator-class,
#                                 minus the product agent's verbs)
#   <ws>/repos/<repo>[/...]       orchestrator (reads; the solo agent builds)
#   <ws>/products/<p>[/...]       orchestrator (same powers, same refusals,
#                                 different standpoint)
#   <ws>[/...not under repos]     root
#   anywhere else                 other        (not the plane's concern)
#
# CEL_ROLE=core in the environment says so outright, because core's cwd is a
# plain directory a human could also be standing in - path alone is not
# enough to be sure. CEL_ROLE=solo does the same for a solo agent: it stands
# exactly where an orchestrator stands (the product's directory), so only the
# launch can say which of the two it is. CEL_ROLE=member is a team member
# (`cel agent start member`): it stands in its team's directory or worktree, which
# path alone would read as root. CEL_ROLE=lead is a product's lead (`cel agent
# start lead`), which stands under <ws>/.cel/ - root by path - and is judged
# by _guard_lead. CEL_ROLE=reviewer is read by guard_classify itself, and
# orchestrator is what the path says; any OTHER
# non-empty CEL_ROLE (a retired role such as worker or console, a typo) fails
# closed as solo - builder verbs, never a merge - rather than falling back to
# the path, where it could read as an orchestrator or root.
guard_role_of() { # <cwd>
  local p="$1"
  case "${CEL_ROLE:-}" in
    core|solo|member|lead) printf '%s' "$CEL_ROLE"; return 0;;
    ''|reviewer|orchestrator) ;;
    *) printf solo; return 0;;
  esac
  local core="${CEL_CORE_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/core}"
  case "$p" in "$core"|"$core"/*) printf core; return 0;; esac
  local d="$p"
  while [ -n "$d" ] && [ "$d" != "/" ]; do
    if [ -f "$d/workspace.yaml" ]; then
      case "$p" in
        "$d"/repos/*|"$d"/products/*) printf orchestrator;;
        *)            printf root;;
      esac
      return 0
    fi
    d="${d%/*}"
  done
  printf other
}

# allow | deny <reason>.
#
# The deny list is EXPLICIT VERBS paired with the thing they mutate, not a
# heuristic about "dangerous-looking" commands. The cost of a false deny is a
# coordinator that has to hand a typo fix to the solo agent; the cost of a
# false allow is an unreviewed write. When in doubt the list errs towards deny,
# and the refusal always says what to do instead.

# An orchestrator owns the STATE of its own checkout, never its authorship:
# nobody else stands over that checkout, so keeping `main` current in it (and
# moving onto a PR branch to run it locally, and back) is its job. Moving
# between refs that ALREADY EXIST creates nothing and discards nothing.
#
# The line: exactly one ref, no flag that creates (-b/-B/-c/-C/--orphan/
# --track/--detach), no `--` or path (that discards working-tree state), and
# nothing that reaches into ANOTHER checkout (-C, --git-dir, --work-tree, or
# a herdr worktree).
_guard_orch_owns_checkout() { # <command> -> 0 = allow
  local c="$1"
  c="${c#"${c%%[![:space:]]*}"}"
  # Reaching into another checkout is never this checkout's state.
  case "$c" in *" -C "*|*--git-dir*|*--work-tree*|*.herdr/worktrees*) return 1;; esac
  # The verb has to BE the command: in a chain, half of it goes unexamined
  # (and a newline is a chain: bash runs the next line as its own command).
  case "$c" in *"&"*|*"|"*|*";"*|*'`'*|*'$('*|*">"*|*"<"*|*$'\n'*) return 1;; esac
  local -a t
  read -r -a t <<<"$c"
  local n=${#t[@]}
  case "${t[0]:-} ${t[1]:-}" in
    "git checkout"|"git switch")
      [ "$n" -eq 3 ] || return 1
      local ref="${t[2]}"
      case "$ref" in -*|.|..|*/) return 1;; esac
      # An existing path is a discard (`git checkout src/x.ts`), not a move.
      [ -e "$ref" ] && return 1
      return 0;;
    "git branch")
      # Lowercase -d only: it refuses to delete unmerged work. -D/-m/-M do not.
      [ "$n" -eq 4 ] && [ "${t[2]}" = "-d" ] || return 1
      case "${t[3]}" in -*) return 1;; esac
      return 0;;
    "gh pr")
      case "${t[2]:-}" in
        checkout)
          # Explicit so that a later tightening of the gh rules below cannot
          # silently regress it.
          [ "$n" -eq 4 ] || return 1
          case "${t[3]}" in -*) return 1;; esac
          return 0;;
        edit)
          # A label is a workflow signal (preview deploy, triage), not PR
          # content. Any other flag is editing somebody else's pull request.
          [ "$n" -ge 5 ] || return 1
          case "${t[3]}" in -*) return 1;; esac
          local i=4
          while [ "$i" -lt "$n" ]; do
            case "${t[$i]}" in
              --add-label|--remove-label)
                i=$((i+1)); [ "$i" -lt "$n" ] || return 1
                case "${t[$i]}" in -*) return 1;; esac;;
              --add-label=*|--remove-label=*) ;;
              *) return 1;;
            esac
            i=$((i+1))
          done
          return 0;;
      esac
      return 1;;
  esac
  return 1
}

# THE COMMANDS A LINE RUNS, READ AS BASH READS THEM: one command per output
# line. Every adapter - the claude hook, omp/pi and OpenCode, all through
# guard-classify.sh - hands the classifier the tool call's command text as it
# is, newlines included, so a newline ends a command here as it does in bash,
# and so do `;`, `&`, `|`, `&&`, `||`, `(`, `)`, `$(...)` and backquotes (a
# redirection's `&`, as in 2>&1 or &>, does not). What bash runs no command
# from is DATA, kept out of the commands:
# - a heredoc body (<<EOF, <<-EOF, <<'EOF') whose reader is a DATA SINK:
#   the command it is given to, and every command that command pipes into,
#   is one of cat, tee, cel, read, jq, yq, echo, printf, wc, head, tail,
#   uniq, cut, tr, grep, rg, diff, cmp, base64, the sha/md5 sums, column,
#   fold, fmt, nl, tac, rev, paste, iconv, mapfile/readarray (without -C),
#   `git commit -F -`/`--file=-` and `gh ... --body-file -`/`-F -` - and no
#   file it writes (`>`, `>>`, tee) is run anywhere in the line (named as a
#   command, or handed to chmod, a shell, source, `.`, an interpreter, awk,
#   xargs, crontab or at). Only the $(...) and backquotes an unquoted one
#   expands are commands. Any other reader - a shell, python, node, perl,
#   `$SHELL`, `while read l; do $l; done` - makes the body commands;
# - a newline inside a quoted string ('...', "...", $'...' and its \n,
#   \x0a, \012 or \cj) is a space (with <join>, nothing: a path split across
#   lines) - unless the string is code for a shell (`bash -c`, `sh -c`, `su
#   -c`, `flock -c`, eval, ssh, watch), when it and the string's own `;`, `&`,
#   `|`, `(` and `)` end a command;
# - a comment is dropped, and a backslash before a newline joins the lines.
# Arithmetic - $((...)), ((...)), $[...] and a [...] subscript - opens no
# heredoc. A line this reading cannot be sure of - a quote, an expansion or a
# heredoc left open, a heredoc opened inside a heredoc, a heredoc delimiter
# with `$`, `[` or `]` in it, a `<<` inside a word's [...], or bash 5.3's
# command substitution in the current shell (`${ cmd; }`, `${| cmd; }`: a `${`
# followed by a space, tab, newline or `|`) - is read the cautious way
# instead: every newline and separator ends a command, and so does such a
# `${`, and nothing is data.
# THE TOP-LEVEL VIEW (awk -v TOP=1; _guard_lines' third argument) is the
# commands THIS shell runs itself, for a rule about the shell rather than
# about what a line could reach (guard_omp_own_process): what another program
# is handed stays one word of its command - a quoted string, `bash -c`'s
# included, a heredoc body whoever reads it (only its $(...) and backquotes
# are commands) - and so do the elements of an array literal (`a=(x y)`).
read -r -d '' _GUARD_LINES_AWK <<'AWK' || :
# A heredoc body that is data is quiet: only the commands its $(...) and
# backquotes run are written out.
function emit(x) { if (!qt[d]) { out = out x; cur[cl[d]] = cur[cl[d]] x } }
# A command ends; <sep> is what ended it ("|" a pipe, "n" a newline).
function brk(sep) { out = out "\n"; nseg++; ssep[nseg] = sep; cur[cl[d]] = ""; ws = 1; wb = 0 }
function push(t, code, closer) {
  d++; st[d] = t; cf[d] = code; pc[d] = 0; ac[d] = closer
  if (t == "T" || t == "C" || t == "B" || t == "A") { cl[d] = d; cur[d] = ""; qt[d] = 0 } else { cl[d] = cl[d - 1]; qt[d] = t == "H" || qt[d - 1] }
}
function pop() { if (d > 0) d--; else bad = 1 }
# Does the command so far hand its next quoted word to a shell as code?
function iscode(x) {
  if (TOP) return 0
  gsub(/[\047"\\]/, "", x)
  if (x ~ /(^|[^A-Za-z0-9_.-])(ba|z|da|k|mk|a)?sh([ \t].*)?[ \t]-[A-Za-z]*c/) return 1
  if (x ~ /(^|[^A-Za-z0-9_.-])(su|flock|script)([ \t].*)?[ \t](-[A-Za-z]*c|--command)/) return 1
  return x ~ /(^|[^A-Za-z0-9_.-])(eval|ssh|watch)([ \t]|$)/
}
function words(x) { gsub(/[\047"\\]/, "", x); gsub(/[ \t]+/, " ", x); sub(/^ /, "", x); sub(/ $/, "", x); return x }
# The word a command runs: past assignments, keywords and wrappers.
function firstword(x,   n, a, i) {
  n = split(words(x), a, " "); i = 1
  while (i <= n) {
    if (a[i] ~ /^[A-Za-z_][A-Za-z0-9_]*=/ || a[i] ~ /^(if|then|else|elif|do|done|while|until|fi|!|\{|\}|time)$/) { i++; continue }
    if (a[i] ~ /^(.*\/)?(sudo|doas|env|command|builtin|exec|nohup|nice|ionice|setsid|stdbuf|timeout)$/) {
      i++; while (i <= n && (a[i] ~ /^-/ || a[i] ~ /^[0-9.]+[smhd]?$/)) i++
      continue
    }
    break
  }
  return i <= n ? a[i] : ""
}
function base(w) { sub(/^.*\//, "", w); return w }
# GROUPS, and the functions down to stays(): which quoted brackets are a search's own text. Each reads by a CLOSED LIST: what is not
# named here, or not spelled plainly, is not vouched for, and the bracket stays as it was. So a gap in a list costs a false refusal.
# Is <x> spelled plainly: bare letters and signs, quoted text, and names by themselves ($f, ${f}) that the line sets by an assignment
# or a `for`, if at all? Not a brace list, $'...', $_, ${f:-...} or a sum: each gives a word that is not to be seen in the line.
function plain(x,   t, w) {
  while (x != "") {
    if (!match(x, /^([ \t]+|[A-Za-z0-9_.\/:,=+@%^~*?<>&-]+|\\.|\047[^\047]*\047|"([^"\\`$]|\\.|\$([A-Za-z_][A-Za-z0-9_]*|\{[A-Za-z_][A-Za-z0-9_]*\}|[ |)\/]))*\$?"|\$([A-Za-z_][A-Za-z0-9_]*|\{[A-Za-z_][A-Za-z0-9_]*\})|\{[ \t]|\{\}|\}|\[\[?[ \t]|\]|!)/)) return 0
    t = substr(x, 1, RLENGTH); x = substr(x, RLENGTH + 1)
    if (t ~ /^[\047\\]/) continue
    while (match(t, /\$\{?[A-Za-z_][A-Za-z0-9_]*/)) {
      w = substr(t, RSTART, RLENGTH); t = substr(t, RSTART + RLENGTH); sub(/^\$\{?/, "", w)
      if (w !~ /^([a-z][a-z0-9_]*|[A-Z][A-Z0-9]?|HOME|PWD|TMPDIR|USER)$/) return 0
    }
  }
  return 1
}
# Could a word of <v> begin as an option does: with a dash, a file name that a sign stands for, or either after a name that is empty?
function dashed(v) { return v ~ /(^|[= \t"\047])(\$\{?[A-Za-z0-9_]+\}?)*[-*?[]/ || v ~ /\\/ }
# The command of <x>: CW its word and REST what follows, past keywords, `time`, `command`, `timeout 9` and assignments. 1 when there
# is one, 0 when nothing runs (an assignment, `for f in ...`, `done`), -1 when it is not plain: a name that steers programs (PATH), or
# a value that could stand for an option.
function lead(x,   w, v) {
  CW = ""; REST = ""
  for (;;) {
    sub(/^[ \t]+/, "", x)
    if (x == "") return 0
    if (match(x, /^([a-z_][a-z0-9_]*|[A-Z][A-Z0-9]?|LC_[A-Z]+|LANG|TZ)=("[^"\\]*"|\047[^\047]*\047|[^\047"\\ \t])*([ \t]+|$)/)) {
      v = substr(x, 1, RLENGTH); x = substr(x, RLENGTH + 1)
      if (dashed(v)) return -1
      continue
    }
    match(x, /^[^ \t]+/); w = substr(x, 1, RLENGTH); x = substr(x, RLENGTH + 1)
    if (w ~ /^(done|fi|\})$/) return 0
    if (w == "for") return x ~ /^[ \t]+([a-z][a-z0-9_]*|[A-Z][A-Z0-9]?)([ \t]|$)/ && !dashed(x) ? 0 : -1
    if (w ~ /^(\/usr\/bin\/)?timeout$/ && match(x, /^[ \t]+[0-9.]+[smhd]?[ \t]/)) x = substr(x, RLENGTH)
    else if (w !~ /^(if|then|else|elif|do|while|until|!|\{|command|(\/usr\/bin\/)?time)$/) { CW = w; REST = x; return 1 }
  }
}
# Does this command, as far as it is read, take a quoted word as a pattern or a program of its own? A search or a filter, by its bare
# name or in a system folder; `git grep`; grep behind xargs; gh with a jq program.
function filter(x) {
  if (lead(x) != 1) return 0
  sub(/^\/(usr\/)?bin\//, "", CW)
  if (CW ~ /^([ef]?grep|rg|g?sed|[gmn]?awk|jq)$/) return 1
  if (CW == "git") return REST ~ /^([ \t]+(--no-pager|-C[ \t]+("[^"\\]*"|[^ \t\047"\\]+)))*[ \t]+grep([ \t]|$)/
  if (CW == "gh") return REST ~ /^[ \t]+(api|(pr|run|issue|repo|release)[ \t]+(view|list|checks))[ \t]/ && REST ~ /[ \t](-q|--jq)[ \t=]/
  return CW == "xargs" && REST ~ /^([ \t]+(-[0rt]+|-[nPL][ \t]*[0-9]+|-I[ \t]*\{\}))*[ \t]+[ef]?grep([ \t]|$)/
}
# A sed program of addresses, s with plain flags, and the one-letter commands that print, delete or hold: no e, w, r, label or text.
function sedplain(t,   c, k, n, sep) {
  for (;;) {
    sub(/^[ \t;{}]+/, "", t)
    if (t == "") return 1
    while (match(t, /^([0-9]+|\$|\/([^\/\\]|\\.)*\/I?)[ \t]*[,!]?[ \t]*/)) t = substr(t, RLENGTH + 1)
    c = substr(t, 1, 1); t = substr(t, 2)
    if (c == "s") {
      sep = substr(t, 1, 1)
      if (sep !~ /[\/|#,@:%~+!_]/) return 0
      for (k = 2; n < 2; k++) {
        if (k > length(t)) return 0
        c = substr(t, k, 1)
        if (c == "\\") k++; else if (c == sep) n++
      }
      n = 0; t = substr(t, k)
      if (!match(t, /^[gpiIm0-9]*/)) return 0
      t = substr(t, RLENGTH + 1)
    } else if (c !~ /^[pdqDPgGhHxnNl=]$/) return 0
    if (t !~ /^([ \t;}]|$)/) return 0
  }
}
# The words after <w>, which has spellings that start a program: is each word in one piece, and none of them such a spelling, or one
# that could turn into it: an option with a name in it, a name that may be empty before a dash, a sign that stands for file names?
function careful(w, x,   t, q, seen, want, u) {
  for (;;) {
    sub(/^[ \t]+/, "", x)
    if (x == "") return 1
    if (!match(x, /^(-[Ft])?(\047[^\047]*\047|"[^"\\]*"|[^ \t\047"\\]+)([ \t]+|$)/)) return 0
    t = substr(x, 1, RLENGTH); x = substr(x, RLENGTH + 1); sub(/[ \t]+$/, "", t)
    if (t !~ /^["\047]/ && t ~ /^(\$\{?[A-Za-z0-9_]+\}?)*[*?[]/) return 0
    q = t ~ /^\047/; if (t ~ /^[\047"]/) t = substr(t, 2, length(t) - 2)
    if (!q && t ~ /^(-.*\$|(\$\{?[A-Za-z0-9_]+\}?)+-)/) return 0
    if (w == "sort") { if (t ~ /^--/) return 0 }
    else if (w == "rg") { if (t ~ /^--(pre|hostname-bin)/) return 0 }
    else if (w == "git") { if (t ~ /^(-[A-Za-z0-9]*O|--(op|text|ext))/) return 0 }
    else if (want == "arg") want = ""
    else if (want == "program" || (!seen && t !~ /^-/)) {
      if (!q && t ~ /[$`]/) return 0
      u = t; gsub(/\|\|/, "", u)
      if (w ~ /sed$/ ? !sedplain(t) : u ~ /system|[@|]/) return 0
      seen = 1; want = ""
    } else if (t ~ /^-/) {
      if (w ~ /sed$/) { if (t ~ /^-[nErsuz]*e$/) want = "program"; else if (t !~ /^-[nErsuz]*i?$/) return 0 }
      else if (t ~ /^-[Fv]$/) want = "arg"
      else if (t !~ /^-F/) return 0
    }
  }
}
# Is this command one of the few that only print, count or look? None can run a file or a program, or put what it reads into a name.
# What one writes to a file does not matter: nothing on the list runs it, or reads it into the shell - but for git and gh, whose
# settings name programs (stays()).
function harmless(x,   r) {
  if (!plain(x)) return 0
  r = lead(x)
  if (r < 1) return r == 0
  sub(/^\/(usr\/)?bin\//, "", CW)
  if (CW ~ /^(cat|head|tail|wc|cut|tr|uniq|nl|echo|ls|cd|pwd|sleep|date|stat|true|false|:|test|\[|\[\[)$/) return 1
  if (CW == "printf") return REST ~ /^[ \t]+["\047]?[A-Za-z0-9%\\]/ # not -v, which sets a name
  if (CW == "sort") return careful(CW, REST)
  return filter(x) && (CW !~ /^(rg|git|g?sed|[gmn]?awk)$/ || careful(CW, REST))
}
# Could this command write a file, other than to nowhere?
function writes(x) {
  gsub(/[0-9&]?>(&[0-9]|[ \t]*\/dev\/null)/, "", x)
  return x ~ />|uniq|(sed|sort)[ \t](.*[ \t])?-[A-Za-z]*[io]/
}
# Does what the line's searches and filters print stay out of every shell? They can print their quoted words (a sed or awk program, a
# jq string, a here-string), and a shell that reads those has the group unquoted. It does when every command of the line is a
# harmless() one. An output made into words of the line, $(...), <(...) or `...`, is not vouched for: what closes it stands first in
# the text after it, as a command no list has. A function that takes a filter's name does no harm: its body is held to the same list,
# and the words it is given ($1) are no plain names.
function stays(   n, a, j, git, wrote) {
  for (j in mark) n = 1
  if (!n) return 0
  n = split(out, a, "\n")
  for (j = 1; j <= n; j++) {
    if (!harmless(a[j])) return 0
    if (CW ~ /^(git|gh)$/) git = 1
    if (writes(a[j])) wrote = 1
  }
  return !(git && wrote)
}
# Is this command a data sink for a heredoc it reads?
function sink(x,   w) {
  w = words(x); sub(/ .*/, "", w)
  if (w == "for" || w == "select") return 1
  w = base(firstword(x))
  if (w == "") return 1
  if (w ~ /^(cat|tee|cel|cel-linear|read|jq|yq|echo|printf|true|:|wc|head|tail|uniq|cut|tr|grep|egrep|fgrep|rg|diff|cmp|base64|sha1sum|sha256sum|sha512sum|md5sum|column|fold|fmt|nl|tac|rev|paste|iconv)$/) return 1
  x = " " words(x) " "
  if (w == "mapfile" || w == "readarray") return x !~ / -[A-Za-z]*C/
  if (w == "git") return x ~ / commit / && x ~ /( -F ?-|--file[= ]-) /
  if (w == "gh") return x ~ /(--body-file[= ]-| -F ?-) /
  return 0
}
# The files a command writes, by base name: > >> >| targets and tee's.
function targets(x,   n, a, i, w, t, tee, r) {
  n = split(words(x), a, " "); tee = base(firstword(x)) == "tee"; r = ""
  for (i = 1; i <= n; i++) {
    w = a[i]; t = ""
    if (w ~ /^[0-9]*>[>|]?$/) t = a[i + 1]
    else if (w ~ /^[0-9]*>[>|]?[^&]/) { t = w; sub(/^[0-9]*>[>|]?/, "", t) }
    else if (tee && w !~ /^-/ && base(w) != "tee") t = w
    if (t != "") r = r " " base(t)
  }
  return r
}
# Does this command run the file <t> (or hand it to something that does)?
function executes(x, t,   n, a, i, w) {
  w = base(firstword(x))
  if (w == t) return 1
  if (w !~ /^(chmod|bash|sh|zsh|dash|ksh|mksh|ash|fish|csh|tcsh|source|\.|python[0-9.]*|perl|ruby|node|nodejs|php|deno|bun|awk|gawk|mawk|nawk|crontab|at|batch|eval|xargs|install)$/) return 0
  n = split(words(x), a, " ")
  for (i = 2; i <= n; i++) if (base(a[i]) == t) return 1
  return 0
}
# Heredoc k's body is data when its reader, and all it pipes into - a whole
# compound command (while ... done, if ... fi, { ... }, ( ... )) included -
# are sinks.
function datasink(k,   j, r, w, depth) {
  r = ""; depth = 0
  for (j = hseg[k]; j <= nseg; j++) {
    if (!sink(S[j])) return 0
    r = r targets(S[j])
    w = words(S[j]); sub(/ .*/, "", w)
    if (w ~ /^(while|until|for|select|if|case|\{)$/) depth++
    else if (w ~ /^(done|fi|esac|\})$/) depth--
    if (ssep[j] == "(") depth++
    else if (ssep[j] == ")") depth--
    if (depth <= 0 && ssep[j] != "|") { tg[hid[k]] = r; return 1 }
    if (ssep[j] == "|" && S[j + 1] ~ /^[ \t]*$/ && ssep[j + 1] == "n") return 0
  }
  return 0
}
function num(h, b,   i, v) {
  v = 0
  for (i = 1; i <= length(h); i++) v = v * b + index("0123456789abcdef", tolower(substr(h, i, 1))) - 1
  return v
}
# The length of the $'...' escape at x[i] when it is a newline, else 0.
function escnl(x, i,   r) {
  r = substr(x, i + 1, 9)
  if (r ~ /^n/) return 2
  if (r ~ /^c[jJ]/) return 3
  if (match(r, /^x[0-9A-Fa-f][0-9A-Fa-f]?/) || match(r, /^u[0-9A-Fa-f][0-9A-Fa-f]?[0-9A-Fa-f]?[0-9A-Fa-f]?/) \
      || match(r, /^U[0-9A-Fa-f][0-9A-Fa-f]?[0-9A-Fa-f]?[0-9A-Fa-f]?[0-9A-Fa-f]?[0-9A-Fa-f]?[0-9A-Fa-f]?[0-9A-Fa-f]?/))
    return num(substr(r, 2, RLENGTH - 1), 16) == 10 ? RLENGTH + 1 : 0
  if (match(r, /^[0-7][0-7]?[0-7]?/)) return num(substr(r, 1, RLENGTH), 8) == 10 ? RLENGTH + 1 : 0
  return 0
}
# A heredoc operator at x[i] (`<<` or `<<-`, then its word): the index of its
# last character, with HW its delimiter, HQ whether it is quoted, HS `<<-`;
# a delimiter with $, [ or ] in it (`$'EOF'`, `2]`) sets bad.
function heredoc(x, i,   j, m, c, w, q, k) {
  m = length(x); j = i + 2; HS = 0
  if (substr(x, j, 1) == "-") { HS = 1; j++ }
  while (j <= m && substr(x, j, 1) ~ /[ \t]/) j++
  w = ""; q = 0
  while (j <= m) {
    c = substr(x, j, 1)
    if (c ~ /[ \t;&|()<>]/) break
    if (c ~ /[$\[\]]/) bad = 1
    if (c == "\047" || c == "\"") {
      k = index(substr(x, j + 1), c); if (!k) return 0
      q = 1; w = w substr(x, j + 1, k - 1); j += k + 1; continue
    }
    if (c == "\\") { q = 1; w = w substr(x, j + 1, 1); j += 2; continue }
    w = w c; j++
  }
  if (w == "" && !q) return 0
  HW = w; HQ = q
  return j - 1
}
function hstart() {
  hmode = hc[hk] ? "code" : hq[hk] ? "skip" : "expand"
  if (hmode == "expand") push("H", 0, "")
  hdp = d
}
function lex(   li, line, m, cont, ci, c, nx, pv, t, k, b) {
  split("", st); split("", cf); split("", pc); split("", ac); split("", cl); split("", cur); split("", qt)
  split("", hd); split("", hq); split("", hs); split("", hid); split("", hseg); split("", hc); split("", ssep); split("", tg)
  d = 0; st[0] = "T"; cf[0] = 0; pc[0] = 0; cl[0] = 0; cur[0] = ""; qt[0] = 0; ws = 1; wb = 0; out = ""
  nh = 0; hn = 0; hact = 0; bad = 0; nseg = 0; split("", mark)
  for (li = 1; li <= nl; li++) {
    line = L[li]; m = length(line); cont = 0
    if (hact) {
      b = line; if (hs[hk]) sub(/^\t+/, "", b)
      if (b == hd[hk] && d == hdp) {
        if (hmode == "expand") pop()
        brk("n")
        if (++hk > nh) { hact = 0; nh = 0 } else hstart()
        continue
      }
      if (hmode == "skip") continue
    }
    for (ci = 1; ci <= m; ci++) {
      c = substr(line, ci, 1); nx = substr(line, ci + 1, 1); pv = ci > 1 ? substr(line, ci - 1, 1) : ""; t = st[d]
      # quoted text: a separator in one handed to a shell as code ends a command
      if (t == "S" || t == "Q" || t == "D") {
        if (GROUPS && c == "(" && !cf[d] && pv ~ /[@?*+!]/ && filter(cur[cl[d]])) mark[li, ci] = 1
        if (cf[d] && (c == ";" || c == "|" || c == "(" || c == ")" || (c == "&" && nx != ">" && pv != ">" && pv != "<"))) { brk(c); continue }
      }
      if (t == "S") { if (c == "\047") pop(); emit(c); continue }
      if (t == "Q") {
        if (c == "\047") { pop(); emit(c); continue }
        if (c == "\\") {
          k = escnl(line, ci)
          if (k) { if (cf[d]) brk(";"); else emit(J); ci += k - 1; continue }
          emit(c nx); ci++; continue
        }
        emit(c); continue
      }
      if (c == "\\") {
        if (ci == m && li < nl && t != "P") { cont = 1; break }
        emit(c nx); ci++; ws = 0; continue
      }
      # expansions open in commands, double quotes, heredoc bodies and ${...}
      if (c == "$" && nx == "(" && substr(line, ci + 2, 1) == "(") { emit("$(("); push("A", 0, ")"); ci += 2; continue }
      if (c == "$" && nx == "[") { emit("$["); push("A", 0, "]"); ci++; continue }
      if (c == "$" && nx == "(") { emit("$("); push("C", 0, ")"); brk("("); ci++; continue }
      if (c == "$" && nx == "{") {
        # bash 5.3: ${ cmd; } and ${| cmd; } run commands - read cautiously
        if (ci + 1 == m || substr(line, ci + 2, 1) ~ /[ \t|]/) bad = 1
        emit("${"); push("P", 0, "}"); ci++; ws = 0; continue
      }
      if (c == "`") {
        if (t == "B") { brk("`"); pop(); emit(c); ws = 0 } else { emit(c); push("B", 0, "`"); brk("`") }
        continue
      }
      if (t == "D" || t == "H") {
        if (c == "\"" && t == "D") pop()
        emit(c); continue
      }
      if (t == "P") {
        if (c == "}") pop()
        else if (c == "\"") push("D", 0, "\"")
        else if (c == "\047" && st[d - 1] != "D" && st[d - 1] != "H") push("S", 0, "\047")
        emit(c); continue
      }
      if (t == "A") {
        if (ac[d] == "]") {
          if (c == "[") pc[d]++
          else if (c == "]") { if (pc[d] > 0) pc[d]--; else { emit(c); pop(); ws = 0; continue } }
        } else if (c == "(") pc[d]++
        else if (c == ")") {
          if (pc[d] > 0) pc[d]--
          else if (nx == ")") { emit("))"); pop(); ci++; ws = 0; continue }
        }
        emit(c); continue
      }
      # TOP: an array literal's elements are words of the assignment
      if (t == "R") {
        if (c == "\047") push("S", 0, "\047")
        else if (c == "$" && nx == "\047") { push("Q", 0, "\047"); emit("$\047"); ci++; continue }
        else if (c == "\"") push("D", 0, "\"")
        else if (c == "(") pc[d]++
        else if (c == ")") { if (pc[d] > 0) pc[d]--; else { emit(c); pop(); ws = 0; continue } }
        emit(c); continue
      }
      # a command: T (the line), C ($(...)), B (`...`)
      if (c == "\047") { push("S", iscode(cur[cl[d]]), "\047"); emit(c); ws = 0; continue }
      if (c == "$" && nx == "\047") { push("Q", iscode(cur[cl[d]]), "\047"); emit("$\047"); ci++; ws = 0; continue }
      if (c == "\"") { push("D", iscode(cur[cl[d]]), "\""); emit(c); ws = 0; continue }
      if (c == "#" && ws) break
      if (c == "(" && nx == "(" && ws) { emit("(("); push("A", 0, ")"); ci++; continue }
      if (c == "<" && nx == "<") {
        if (substr(line, ci + 2, 1) == "<") { emit("<<<"); ci += 2; ws = 1; wb = 0; continue }
        # inside a word's [...] (`x[1<<2]=3`) it is arithmetic: be cautious
        if (wb > 0) bad = 1
        k = heredoc(line, ci)
        if (k) {
          if (hact) bad = 1
          nh++; hn++; hd[nh] = HW; hq[nh] = HQ; hs[nh] = HS; hid[nh] = hn; hseg[nh] = nseg + 1
          emit(substr(line, ci, k - ci + 1)); ci = k; ws = 0; continue
        }
        emit("<<"); ci++; ws = 1; wb = 0; continue
      }
      if (c == "&" && (nx == ">" || pv == ">" || pv == "<")) { emit(c); ws = 1; wb = 0; continue }
      if (c == "|") { if (nx == "|") { brk("o"); ci++ } else { if (nx == "&") ci++; brk("|") } continue }
      if (c == "&") { if (nx == "&") { brk("o"); ci++ } else brk("&"); continue }
      if (c == ";") { brk(";"); continue }
      if (c == "(" && TOP && pv == "=" && !ws) { emit(c); push("R", 0, ")"); continue }
      # a ( right after < or > opens a process substitution: a frame the ) of which closes like $(...) does, so a # after it is part of the word
      if (c == "(" && (pv == "<" || pv == ">")) { push("C", 0, ")"); brk("("); continue }
      if (c == "(") { pc[d]++; brk("("); continue }
      if (c == ")") {
        if (t == "C" && pc[d] == 0) { brk(")"); pop(); emit(c); ws = 0; continue }
        if (pc[d] > 0) pc[d]--
        brk(")"); continue
      }
      if (c == "[") wb++
      else if (c == "]" && wb > 0) wb--
      emit(c)
      if (c == " " || c == "\t" || c == "<" || c == ">") { ws = 1; wb = 0 } else ws = 0
    }
    if (li == nl || cont) continue
    # the end of a line
    t = st[d]
    if (t == "S" || t == "Q" || t == "D" || t == "H" || t == "P") { if (cf[d]) brk("n"); else emit(J); continue }
    if (t == "A" || t == "R") { emit(" "); continue }
    brk("n")
    if (nh > 0 && !hact) {
      split(out, S, "\n")
      for (k = 1; k <= nh; k++) hc[k] = !TOP && ((hid[k] in force) || !datasink(k))
      hact = 1; hk = 1; hstart()
    }
  }
}
# Is a file a data heredoc wrote run anywhere in the line? Then that body is
# commands: read the line again with it so.
function rerun(   n, a, h, nt, T, i, j, again) {
  if (bad || TOP) return 0
  n = split(out, a, "\n"); again = 0
  for (h in tg) {
    if (h in force) continue
    nt = split(tg[h], T, " ")
    for (i = 1; i <= nt && !(h in force); i++)
      for (j = 1; j <= n; j++) if (executes(a[j], T[i])) { force[h] = 1; again = 1; break }
  }
  return again
}
{ s = NR > 1 ? s "\n" $0 : $0 }
END {
  nl = split(s, L, "\n")
  for (pass = 0; pass < 8; pass++) { lex(); if (!rerun()) break }
  # GROUPS: the text itself, less the brackets marked in it; as it is when this reading is not sure of it, or of where they are printed
  if (GROUPS) {
    if (!(bad || d != 0 || hact || pass == 8) && stays()) {
      for (k in mark) { split(k, at, SUBSEP); L[at[1]] = substr(L[at[1]], 1, at[2] - 1) "\004" substr(L[at[1]], at[2] + 1) }
      s = L[1]; for (i = 2; i <= nl; i++) s = s "\n" L[i]
    }
    printf "%s", s
    exit
  }
  # not sure of it: every newline and separator ends a command
  if (bad || d != 0 || hact || pass == 8) {
    gsub(/\\\n/, "", s)
    gsub(/[;&|()`\n]+|\$[([]|\$\{[ \t\n|]/, "\n", s)
    out = s
  }
  printf "%s", out
}
AWK
# The commands a line runs, one per line, memoised per guard call: _GLN is _guard_lines of the text. The lexer runs once per text, in a
# subshell whose output is kept here, since a memo written inside the caller's own $( ) would be lost with that subshell.
_guard_lines_memo() { # <command> -> _GLN
  local key="lines"$'\x1f'"$1"
  if [ -z "${_GRO_MEMO[$key]+x}" ]; then _GRO_MEMO[$key]="$(_guard_lines "$1")"; fi
  _GLN="${_GRO_MEMO[$key]}"
}
_guard_lines() { # <command> [join] [top] -> the commands it runs, one per line
  # If the reader itself fails, the cautious split: never an empty, allowed line.
  local s t="$1"
  case "$t" in *=*eval*) _guard_eval_vars "$t"; t="$_GEV" ;; esac
  s="$(printf '%s' "$t" | LC_ALL=C awk -v J="${2- }" -v TOP="${3-}" "$_GUARD_LINES_AWK" 2>/dev/null)" && { printf '%s' "$s"; return 0; }
  s="${t//$'\\\n'/}"; s="${s//\$\(/$'\n'}"; s="${s//\$\[/$'\n'}"
  s="${s//\$\{[[:space:]|]/$'\n'}"
  printf '%s' "${s//[;&|()\`]/$'\n'}"
}
# THE TEXT WITHOUT THE BRACKETS OF A QUOTED PATTERN. Bash expands no glob inside quotes, so in `grep -E 'x.*(a b|c)' f` the `*(` is
# the search's own. Its `(` is written \004 where the word is an argument of a search or a filter (awk's filter()) and nothing in
# the line hands what that prints to a shell (awk's stays()). Every other quoted `*(` stays: a string for a second shell (bash -c,
# eval, ssh), a value given to a name, or what echo prints can be read by a shell later, as a glob.
_guard_quoted_groups() { # <text> -> _GQG
  _GQG="$(printf '%s' "$1" | LC_ALL=C awk -v GROUPS=1 -v J=' ' "$_GUARD_LINES_AWK" 2>/dev/null)" && [ -n "$_GQG" ] || _GQG="$1"
}
# EVAL OF A NAME THE LINE SETS: `c="git push ..."; eval "$c && true"` runs the text the line gave c, in plain sight, so the reader
# is handed eval's text with each $c and ${c} in it - wherever it stands, quoted or not, and in single quotes too (eval expands
# that itself) - given that literal, in eval's place, quoted: eval's string is code to it. Every literal the line gives a name
# counts, a text each (64 at most), and a name the line copies one into, whole or in part (`d=$c`, `d="${c} x"`), has the
# copies' literals: one hop. A value the line works out at run time, or one that would need a quote the text holds, stays as
# written, and so does an eval whose arguments hold a backquote or a backslash outside double quotes: a string built at run time
# is the guard's limit.
_guard_eval_vars() { # <command> -> _GEV: it, with each eval of a name the line sets to a literal given that literal
  # in bytes: the scan's offset (_GEAN) is awk's, in the C locale, and so is every slice here
  local s="$1" rest out n v t re us=$'\x1f' sq="'" LC_ALL=C
  local -A val=() lit=()
  _GEV="$s"
  # the literals: "...", '...', a plain word, or a name's value whole ($c, ${c}) - a copy
  re='(^|[[:space:];&|(])([A-Za-z_][A-Za-z0-9_]*)=("([^"\\]*)"|'"$sq"'([^'"$sq"']*)'"$sq"'|([^][:space:];&|()<>"'"$sq"'\\`$[]+)|(\$[A-Za-z_][A-Za-z0-9_]*|\$\{[A-Za-z_][A-Za-z0-9_]*\})($|[[:space:];&|)]))'
  rest="$s"
  while [[ "$rest" =~ $re ]]; do
    n="${BASH_REMATCH[2]}"; v="${BASH_REMATCH[4]}${BASH_REMATCH[5]}${BASH_REMATCH[6]}${BASH_REMATCH[7]}"
    rest="${BASH_REMATCH[8]}${rest#*"${BASH_REMATCH[0]}"}"
    lit[$n]="${lit[$n]+${lit[$n]}$us}$v"
  done
  [ "${#lit[@]}" -gt 0 ] || return 0
  # one hop: a value naming another name the line sets has that name's literals put in
  for n in "${!lit[@]}"; do
    out=""; rest="${lit[$n]}$us"
    while [ -n "$rest" ]; do
      v="${rest%%"$us"*}"; rest="${rest#*"$us"}"
      if [[ "$v" == *'$'* ]] && _guard_eval_expand "$v" lit; then v="${_GEX//$'\n'/$us}"; fi
      out+="${out:+$us}$v"
    done
    val[$n]="$out"
  done
  re='(^|[[:space:];&|(`])eval[[:space:]]+(--[[:space:]]+)?'
  rest="$s"; out=""
  while [[ "$rest" =~ $re ]]; do
    out+="${rest%%"${BASH_REMATCH[0]}"*}${BASH_REMATCH[0]}"; rest="${rest#*"${BASH_REMATCH[0]}"}"
    _guard_eval_args "$rest" || continue
    _guard_eval_expand "$_GEA" val || continue
    t="$_GEX"
    case "$t" in
      *[\"\$\`\\]*) [[ "$t" != *"$sq"* ]] || continue; t="$sq$t$sq" ;;
      *) t="\"$t\"" ;;
    esac
    out+="$t"; rest="${rest:_GEAN}"; [ -z "$rest" ] || out+=" "
  done
  _GEV="$out$rest"
}
# The text eval runs: its arguments up to the end of their command (an unquoted ;, &, |, ), newline or #, or a redirect),
# with quotes taken off as bash takes them and joined by a space; a $(...) or ${...} is kept as written. _GEAN is how many
# bytes of <text> those arguments take. 1 when they hold what the guard does not follow: a backquote, a backslash outside
# double quotes, an unquoted ( or {, or a quote or a $( left open. One awk pass, so a long string costs its length.
read -r -d '' _GUARD_EVAL_ARGS_AWK <<'AWK' || :
{ s = NR > 1 ? s "\n" $0 : $0 }
END {
  n = length(s); q = ""; w = ""; out = ""; na = 0; inw = 0; ws = 1; dig = 1
  for (i = 1; i <= n; i++) {
    c = substr(s, i, 1)
    if (q == "\047") { if (c == "\047") q = ""; else w = w c; continue }
    y = substr(s, i + 1, 1)
    if (c == "$" && (y == "(" || y == "{")) {
      x = y == "{" ? "}" : ")"; d = 0
      for (j = i + 1; j <= n; j++) { z = substr(s, j, 1); if (z == y) d++; else if (z == x && --d <= 0) break }
      if (j > n) exit 1
      w = w substr(s, i, j - i + 1); i = j; inw = 1; dig = 0; continue
    }
    if (q == "\"") {
      if (c == "\"") q = ""
      else if (c == "`") exit 1
      else if (c == "\\") { if (y == "$" || y == "`" || y == "\"" || y == "\\") { w = w y; i++ } else if (y == "\n") i++; else w = w c }
      else w = w c
      continue
    }
    if (c == " " || c == "\t") { if (inw) { out = out (na++ ? " " : "") w; w = ""; inw = 0 }; continue }
    if (c == ";" || c == "&" || c == "|" || c == ")" || c == "\n") break
    if (c == "<" || c == ">") { if (inw && dig) { i = ws; w = ""; inw = 0 }; break }
    if (c == "#" && !inw) break
    if (c == "\047" || c == "\"") { q = c; dig = 0 }
    else if (c == "`" || c == "\\" || c == "(" || c == "{") exit 1
    else { if (!inw) dig = 1; if (c !~ /[0-9]/) dig = 0; w = w c }
    if (!inw) ws = i
    inw = 1
  }
  if (q != "") exit 1
  if (inw) out = out (na ? " " : "") w
  printf "%d\037%s", i - 1, out
}
AWK
_guard_eval_args() { # <the text after eval> -> _GEA, _GEAN
  local r
  r="$(printf '%s' "$1" | LC_ALL=C awk "$_GUARD_EVAL_ARGS_AWK" 2>/dev/null)" || return 1
  _GEAN="${r%%$'\x1f'*}"; _GEA="${r#*$'\x1f'}"
}
# <text> with each $name and ${name} the line gives literals put in, a text for each of them (the texts multiply): _GEX, one a
# line. The literals go in as they are, with no name in them put in again. 1 when no name was put in, or over 64 texts.
_guard_eval_expand() { # <text> <the name of an associative array: name -> its literals, \x1f between>
  local -n _gex_val="$2"
  local re='^(\{([A-Za-z_][A-Za-z0-9_]*)\}|[A-Za-z_][A-Za-z0-9_]*)' p m n v vs us=$'\x1f' hit=0 i k
  local -a parts res nx
  # the text split once at each $: every piece after the first starts where a $ stood
  IFS='$' read -r -d '' -a parts <<< "$1" || :
  parts[-1]="${parts[-1]%$'\n'}"
  res=("${parts[0]}")
  for ((k = 1; k < ${#parts[@]}; k++)); do
    p="${parts[k]}"; m=""; n=""
    if [[ "${p:0:256}" =~ $re ]]; then m="${BASH_REMATCH[0]}"; n="${BASH_REMATCH[2]:-$m}"; fi
    if [ -n "$n" ] && [ -n "${_gex_val[$n]+x}" ]; then
      p="${p:${#m}}"; nx=()
      for i in "${!res[@]}"; do
        vs="${_gex_val[$n]}$us"
        while [ -n "$vs" ]; do
          v="${vs%%"$us"*}"; vs="${vs#*"$us"}"
          nx+=("${res[i]}$v$p")
          [ "${#nx[@]}" -le 64 ] || return 1
        done
      done
      res=("${nx[@]}"); hit=1
    else
      for i in "${!res[@]}"; do res[i]+="\$$p"; done
    fi
  done
  [ "$hit" = 1 ] || return 1
  printf -v _GEX '%s\n' "${res[@]}"; _GEX="${_GEX%$'\n'}"
}

# A CEL MESSAGE IS DATA, NOT A COMMAND. The text of `cel inbox send <to>
# <message>` and the value of a cel --note, --why, --context, --title,
# --option, --recommend, --happened, --choice, --if-ignored, --effect or
# --group-key (cel pr review, cel decide ask|withdraw|drop, ...)
# is an argument cel stores or sends; no rule about a COMMAND may read it,
# or a reviewer's note or an orchestrator's mail that merely names `cel agent
# start reviewer`, `cel review sync` or CEL_ROLE=x is refused as if it ran
# them. So before the command rules read a line, each such argument is
# replaced by `_` (`--note=x` by `--note=_`), found by a real shell-word split:
# quotes ('', "", $'') and backslashes as bash reads them, a new simple
# command at a newline, ;, &, |, ( or ), and only for a command whose
# program word is exactly `cel` - unquoted, no path, no VAR= in front, after
# cel's global -C/--workspace. `cel inbox send` takes the recipient and the
# message as its first two arguments (cel-inbox send.rs); a flag before them
# is cel's own error, and leaves the message where this does not look.
# FAIL-CLOSED: a line with any code the split does not follow - $(...), a
# backquote, or bash 5.3's ${ cmd; } / ${| cmd; } outside single quotes (a
# double-quoted message expands them), a process substitution <(...) >(...),
# a heredoc, or an unbalanced quote - is left exactly as written, and the
# rules read it as before. So is a line that could make `cel` some other
# program: one that defines a function named cel (`cel()`, `function cel`),
# or uses alias, hash or enable, or names PATH at all. (A shell an earlier
# call changed is the tripwire's known limit: a cel function or PATH set
# there already runs whatever it likes, with or without a message.) The name
# tripwires (forge token, launch and sandbox paths, the suite's environment)
# still read every character of the line as written; the lib-file rules
# (lib/forge.sh, lib/qa-record.sh) read the commands it runs (_guard_lib_call).
read -r -d '' _GUARD_DATA_AWK <<'AWK' || :
function endword(e) {
  if (!inw) return
  nw++; wsA[nw] = wst; weA[nw] = e; wv[nw] = val; inw = 0
}
function mark(k, prefix) {
  if (k < 1 || k > nw) return
  nr++; rs[nr] = wsA[k]; re[nr] = weA[k]; rt[nr] = prefix "_"
}
function flush(   j, k, p) {
  if (nw > 0) {
    # the program word, as written: cel itself, never a path or VAR=x cel
    if (substr(s, wsA[1], weA[1] - wsA[1] + 1) == "cel") {
      j = 2
      while (j <= nw) {
        if (wv[j] == "-C" || wv[j] == "--workspace") j += 2
        else if (wv[j] ~ /^--workspace=/) j++
        else break
      }
      if (wv[j] == "inbox" && wv[j + 1] == "send") mark(j + 3, "")
      for (k = j; k <= nw; k++) {
        if (wv[k] ~ /^--(note|why|context|title|option|recommend|happened|choice|if-ignored|effect|group-key)$/) { mark(k + 1, ""); k++ }
        else if (wv[k] ~ /^--(note|why|context|title|option|recommend|happened|choice|if-ignored|effect|group-key)=/) { p = wv[k]; mark(k, substr(p, 1, index(p, "="))) }
      }
    }
  }
  nw = 0
}
# 1 when the whole line was read; 0 at the first thing it does not follow
function scan(   i, j, c, nx, pv, ch) {
  n = length(s); inw = 0; nw = 0; nr = 0
  for (i = 1; i <= n; i++) {
    c = substr(s, i, 1); nx = substr(s, i + 1, 1); pv = i > 1 ? substr(s, i - 1, 1) : ""
    if (c == "`" || (c == "$" && nx == "(") || (c == "<" && nx == "<") || ((c == "<" || c == ">") && nx == "(")) return 0
    if (c == "$" && nx == "{" && (i + 1 == n || substr(s, i + 2, 1) ~ /[ \t\n|]/)) return 0
    # 2>&1, &>: a redirection, not a separator
    red = c == "&" && (pv == ">" || pv == "<" || nx == ">")
    sep = !red && (c == "\n" || c == ";" || c == "&" || c == "|" || c == "(" || c == ")")
    if (!inw) {
      if (c == " " || c == "\t") continue
      if (sep) { flush(); continue }
      if (c == "#") { while (i < n && substr(s, i + 1, 1) != "\n") i++; continue }
      inw = 1; wst = i; val = ""
    }
    if (c == " " || c == "\t") { endword(i - 1); continue }
    if (sep) { endword(i - 1); flush(); continue }
    if (c == "\\") { if (i == n) return 0; if (nx != "\n") val = val nx; i++; continue }
    if (c == "'") {
      j = index(substr(s, i + 1), "'"); if (!j) return 0
      val = val substr(s, i + 1, j - 1); i += j; continue
    }
    if (c == "$" && nx == "'") {
      for (i += 2; ; i++) {
        if (i > n) return 0
        ch = substr(s, i, 1)
        if (ch == "\\") { val = val substr(s, i, 2); i++; continue }
        if (ch == "'") break
        val = val ch
      }
      continue
    }
    if (c == "\"") {
      for (i++; ; i++) {
        if (i > n) return 0
        ch = substr(s, i, 1)
        if (ch == "\\") { val = val substr(s, i + 1, 1); i++; continue }
        if (ch == "`" || (ch == "$" && substr(s, i + 1, 1) == "(")) return 0
        if (ch == "$" && substr(s, i + 1, 1) == "{" && (i + 1 == n || substr(s, i + 2, 1) ~ /[ \t\n|]/)) return 0
        if (ch == "\"") break
        val = val ch
      }
      continue
    }
    val = val c
  }
  if (inw) endword(n)
  flush()
  return 1
}
{ s = NR > 1 ? s "\n" $0 : $0 }
END {
  # a line that could make `cel` another program blanks nothing
  if (s ~ /(^|[^A-Za-z0-9_.-])cel[ \t]*\(/ || s ~ /(^|[^A-Za-z0-9_])function[ \t\n]+cel([^A-Za-z0-9_.-]|$)/ \
      || s ~ /(^|[^A-Za-z0-9_])(alias|hash|enable)([ \t\n]|$)/ || s ~ /(^|[^A-Za-z0-9_])PATH([^A-Za-z0-9_]|$)/) { printf "%s", s; exit }
  if (!scan() || nr == 0) { printf "%s", s; exit }
  out = ""; at = 1
  for (k = 1; k <= nr; k++) { out = out substr(s, at, rs[k] - at) rt[k]; at = re[k] + 1 }
  printf "%s%s", out, substr(s, at)
}
AWK
_guard_data_blank() { # <command> -> it, with each cel message or note argument replaced by _
  local s
  s="$(printf '%s' "$1" | LC_ALL=C awk "$_GUARD_DATA_AWK" 2>/dev/null)" && { printf '%s' "$s"; return 0; }
  printf '%s' "$1"
}

# THE COMMANDS A SHELL LINE WOULD RUN, one per line, each reduced to the verb
# that would execute. A substring test on the raw text is evaded by spacing,
# quotes, global options before the verb or a chain (`cd x && ...`), and
# refuses `grep "cel pr land"`. So the line is split where a new command
# starts (a newline, `;`, `&`, `|`, `(`, `)`, `$(`, backtick - inside quotes
# too, which errs towards deny: guard_classify hands it _guard_lines' reading,
# where a heredoc or quoted body is data already), quotes are dropped,
# whitespace is collapsed, and from the front of each piece go: env
# assignments, the keywords a script puts in front of a command (if, then,
# else, elif, do, while, until, !, {, }), wrappers given by name or by path
# (bash/sh -c, env, command, exec, nohup, time, xargs, sudo/doas,
# nice/ionice, stdbuf, setsid, timeout N) together with their options and
# the values of the ones that take one
# (`env -u X`, `xargs -n 1`, `xargs -I {}`, `sudo -u root`), a path in front
# of cel/gh/herdr/tea/curl, and the global options between a tool and its
# verb (`-C`/`--workspace` for cel, `-R`/`--repo` for gh). EVAL is read as
# the command its arguments spell, as bash runs it: `eval` (and `builtin
# eval`, `eval --`) goes from the front like a wrapper, the quotes its
# arguments had are dropped with the rest, and _guard_lines has already ended
# a command at each `;`, `&`, `|`, `(` and `)` inside eval's quoted string
# (it is code), so `eval "cd x; git push"` is the commands `cd x` and `git
# push`, at the top level, in a $(...) or in a `bash -c` string alike. Every
# rule that reads a command reads it here. The rules then match the START of
# a piece only.
#
# A TRIPWIRE, NOT A SANDBOX (docs/architecture.md): a variable holding the
# command (`c=cel; $c solo land`) or a script file still runs. What this
# stops is the plausible mistake, spelled any of the ways an agent writes it.
_guard_segments() { # <command> -> one normalised command per line
  printf '%s' "$1" | sed -E 's/\$\(/;/g; s/[`();|&]+/\n/g' | _guard_normalise
}
# The normalising half, line for line: one command in, its verb out.
_guard_normalise() { # stdin: one command per line -> each normalised, on its line ([keep] keeps a leading eval, wrappers before it gone)
  local evs='s#^(builtin )?eval( --)?( |$)##; ta'
  [ -z "${1:-}" ] || evs=''
  tr '\t\r' '  ' | sed -E 's/ +/ /g; s/^ //; s/ $//
    s/^([A-Za-z_][A-Za-z0-9_]*=("[^"]*"|'"'"'[^'"'"']*'"'"'|[^ ]*) )+//
    s/["'"'"']//g; s/ +/ /g; s/^ //; s/ $//
    :a
    s#^[A-Za-z_][A-Za-z0-9_]*=[^ ]* ##; ta
    s#^(if|then|else|elif|do|while|until|!|\{|\})( |$)##; ta
    s#^[^ ]*/(bash|sh|env|command|exec|nohup|time|xargs|sudo|doas|nice|ionice|stdbuf|setsid|timeout)( |$)#\1\2#; ta
    s#^(bash|sh|command|nohup|setsid)( (-o [^ ]+|-[^ ]+))* ##; ta
    '"$evs"'
    s#^env( (-[uC] [^ ]+|--(unset|chdir) [^ ]+|-[^ ]+))* ##; ta
    s#^exec( (-a [^ ]+|-[^ ]+))* ##; ta
    s#^time( (-[fo] [^ ]+|-[^ ]+))* ##; ta
    s#^xargs( (-[adEILnPs] [^ ]+|--(arg-file|delimiter|eof|replace|max-lines|max-args|max-procs|max-chars|process-slot-var) [^ ]+|-[^ ]+))* ##; ta
    s#^(sudo|doas)( (-[ugCDhprtTU] [^ ]+|--(user|group|close-from|chdir|host|prompt|role|type|other-user|command-timeout) [^ ]+|-[^ ]+))* ##; ta
    s#^(nice|ionice)( (-[nct] [^ ]+|--adjustment [^ ]+|-[^ ]+))* ##; ta
    s#^stdbuf( (-[ioe] [^ ]+|-[^ ]+))* ##; ta
    s#^timeout( (-[sk] [^ ]+|-[^ ]+))* [0-9.]+[smhd]? ##; ta
    s#^[^ ]*/(cel|gh|herdr|tea|curl|git)( |$)#\1\2#
    :b
    s#^cel (-C [^ ]+|--workspace[= ][^ ]+)( |$)#cel\2#; tb
    s#^gh (-R [^ ]+|--repo[= ][^ ]+)( |$)#gh\2#; tb
'"$_GUARD_RENAMES_SED"
}

# Does any command in the line start with one of these (extended) patterns?
_guard_starts() { # <command> <ERE...> -> 0 when one does
  local cmd="$1"; shift
  local seg p
  while IFS= read -r seg || [ -n "$seg" ]; do
    for p in "$@"; do
      [[ "$seg" =~ ^($p)( |$) ]] && return 0
    done
  done < <(_guard_segments "$cmd")
  return 1
}

# A FORGE CHANGED BY HAND: curl writing to a Forgejo (/api/v1/) or GitHub
# (api.github.com) API, `tea api` with anything but a plain GET, or one of
# tea's write verbs. `cel pr`, `cel ci` and the land doors are the sanctioned paths;
# these are the same writes with every check skipped.
_guard_forge_raw_write() { # <command> -> 0 when a piece writes to a forge by hand
  local seg
  while IFS= read -r seg || [ -n "$seg" ]; do
    case "$seg" in
      curl|curl\ *) _guard_curl_writes "$seg" && return 0 ;;
      tea\ *) _guard_tea_writes "$seg" && return 0 ;;
    esac
  done < <(_guard_segments "$1")
  return 1
}

# curl at a forge API that writes: a request body in any spelling (-d@x, -dX,
# --data*, --json, -F/--form*, -T/--upload-file), a method other than GET or
# HEAD in any spelling (-X M, -XM, -sXM, --request[=]M), or options read from
# a file (-K/--config), which could carry either. Short options are walked
# letter by letter: one that takes a value ends its group (`-oFILE`).
_guard_curl_writes() { # <segment>
  local seg="$1" w c i j n method="" body=0 data=0 get=0
  [[ "$seg" == */api/v1/* || "$seg" == *api.github.com* ]] || return 1
  local -a t; read -r -a t <<<"$seg"; n=${#t[@]}
  for ((i = 1; i < n; i++)); do
    w="${t[i]}"
    case "$w" in
      --request=*) method="${w#--request=}" ;;
      --request) method="${t[i+1]:-}" ;;
      --data|--data[=-]*) data=1 ;;
      --get) get=1 ;;
      --json|--json=*|--form|--form[=-]*|--upload-file|--upload-file=*|--config|--config=*) body=1 ;;
      --*) ;;
      -?*)
        for ((j = 1; j < ${#w}; j++)); do
          c="${w:j:1}"
          case "$c" in
            d) data=1; break ;;
            F|T|K) body=1; break ;;
            G) get=1 ;;
            X) method="${w:j+1}"; [ -n "$method" ] || method="${t[i+1]:-}"; break ;;
            [HouAebcxwrmEyYzCDPQtU]) break ;;
          esac
        done ;;
    esac
  done
  [ "$body" = 0 ] || return 0
  # -d sends its data as a body, unless -G (--get) puts the data in the query of a GET
  [ "$data" = 0 ] || [ "$get" = 1 ] || return 0
  case "${method^^}" in ""|GET|HEAD) return 1 ;; esac
  return 0
}

# tea: `tea api` unless it is a plain GET with no body, and the write verbs
# of pulls, releases, repos and branches - read past tea's own options (and
# the values of the ones that take one) to find the verb.
_guard_tea_writes() { # <segment>
  local -a t words; read -r -a t <<<"$1"
  mapfile -t words < <(_guard_tea_words "$1")
  local i n=${#t[@]} w
  case "${words[0]:-}" in
    api)
      local method=""
      for ((i = 1; i < n; i++)); do
        w="${t[i]}"
        case "$w" in
          -X|--method) method="${t[i+1]:-}" ;;
          --method=*) method="${w#--method=}" ;;
          -X?*) method="${w#-X}" ;;
          -f|-F|-d|--field|--field=*|--raw-field|--raw-field=*|--data|--data=*|--input|--input=*|-f?*|-F?*|-d?*) return 0 ;;
        esac
      done
      case "${method^^}" in ""|GET) return 1 ;; esac
      return 0 ;;
    pr|pulls|pull)
      case "${words[1]:-}" in merge|m|close|create|c|reopen|open|edit|e|approve|lgtm|a|reject|review) return 0 ;; esac ;;
    issues|issue|i)
      case "${words[1]:-}" in create|c|edit|e|close|reopen|comment) return 0 ;; esac ;;
    labels|label)
      case "${words[1]:-}" in create|c|edit|e|delete|rm) return 0 ;; esac ;;
    release|releases|r)
      case "${words[1]:-}" in create|c|delete|rm|edit|e) return 0 ;; esac ;;
    repo|repos)
      case "${words[1]:-}" in create|fork|delete|migrate|edit) return 0 ;; esac ;;
    branch|branches|b)
      case "${words[1]:-}" in protect|P|unprotect|U) return 0 ;; esac ;;
  esac
  return 1
}

# tea's words: the verb and its arguments, read past tea's own options (and
# the values of the ones that take one).
_guard_tea_words() { # <segment> -> one word per line
  local -a t; read -r -a t <<<"$1"
  local i n=${#t[@]} w
  for ((i = 1; i < n; i++)); do
    w="${t[i]}"
    case "$w" in
      --repo|-r|--login|-l|--remote|-R|--output|-o) i=$((i + 1)) ;;
      -*) ;;
      *) printf '%s\n' "$w" ;;
    esac
  done
}

# A FORGE REVIEW VERDICT IS A PERSON'S. An approval or a request for changes
# posted to the forge reads as a human's code review (lib/solo.sh lets one
# stand in for the recorded verdict), so no agent posts one, in any role:
# - `gh pr review` with --approve/-a or --request-changes/-r (flags after the
#   PR, `--approve=...`, a short group such as `-cr`; the value of -b/-F/-R
#   is skipped);
# - a gh api write to a PR's reviews (`.../pulls/<n>/reviews` and below it:
#   events, dismissals; `repos/<o>/<r>/` or `repositories/<id>/` in front);
# - `gh api graphql` that names add/submit/dismiss of a PullRequestReview, or
#   whose query the guard cannot read: `--input`, a field value from a file
#   (`query=@q.graphql`), an expansion (`$Q`) or one cut off by `$(...)`;
# - curl writing to that path on a forge API;
# - tea's approve (lgtm, a), reject and review, and `tea api` writing to that
#   path. Every prefix of those verbs and of `pulls` counts too (`tea pr r`):
#   tea's own alias table (cmd/pulls/*.go) has only lgtm and a, but its CLI
#   library can match commands by prefix.
# A path is read percent-decoded, case-folded, with doubled slashes squeezed
# and a `#fragment` ignored. The line is read as bash reads it (_guard_lines:
# a newline ends a command, a heredoc body is data), and once more with the
# newlines inside its quoted strings removed (a path split across lines).
# A comment is not a verdict. Quotes are dropped by _guard_segments, so a
# comment body that itself spells `-a` after `gh pr review` is refused too:
# the guard errs towards deny.
_GUARD_FORGE_REVIEWS_RE='(^|/)pulls/[^/]+/reviews([/?#]|$)'
_guard_reviews_path() { # <word> -> 0 when it names a PR's reviews (or below)
  local w="${1,,}"
  while [[ "$w" == *//* ]]; do w="${w//\/\//\/}"; done
  [[ "$w" =~ $_GUARD_FORGE_REVIEWS_RE ]]
}
# The prefixes of tea's verdict verbs: what `tea pulls <word>` may resolve to.
_guard_tea_verdict_word() { # <word>
  local v
  [ -n "$1" ] || return 1
  for v in approve lgtm reject review; do [[ "$v" == "$1"* ]] && return 0; done
  return 1
}
_guard_forge_verdict() { # <command> -> 0 when a piece posts a forge review verdict
  local s j
  s="$(_guard_lines "$1")"
  _guard_forge_verdict_decoded "$s" && return 0
  [[ "$1" == *[$'\n\r']* ]] || return 1
  j="$(_guard_lines "${1//$'\r'/}" "")"
  [ "$j" != "$s" ] && _guard_forge_verdict_decoded "$j"
}
_guard_forge_verdict_decoded() { # <commands> -> as written, then %XX-decoded
  local s="$1" h
  _guard_forge_verdict_in "$s" && return 0
  # %XX decoded: `pulls/5/%72eviews` is the same path to the forge
  while [[ "$s" =~ %([0-9A-Fa-f]{2}) ]]; do
    printf -v h "\\x${BASH_REMATCH[1]}"
    s="${s//"${BASH_REMATCH[0]}"/"$h"}"
  done
  [ "$s" != "$1" ] && _guard_forge_verdict_in "$s"
}
_guard_forge_verdict_in() { # <command>
  local seg w c i j n v graphql
  local -a t words
  while IFS= read -r seg || [ -n "$seg" ]; do
    read -r -a t <<<"$seg"; n=${#t[@]}
    case "$seg" in
      "gh pr "*)
        i=2
        while [ "$i" -lt "$n" ]; do
          case "${t[i]}" in -R|--repo) i=$((i + 2)) ;; -R?*|--repo=*) i=$((i + 1)) ;; *) break ;; esac
        done
        [ "${t[i]:-}" = review ] || continue
        for ((i = i + 1; i < n; i++)); do
          w="${t[i]}"
          case "$w" in
            --approve|--approve=*|--request-changes|--request-changes=*) return 0 ;;
            --body|--body-file|--repo) i=$((i + 1)) ;;
            --*) ;;
            -?*)
              for ((j = 1; j < ${#w}; j++)); do
                c="${w:j:1}"
                case "$c" in
                  a|r) return 0 ;;
                  b|F|R) [ "$j" -lt $((${#w} - 1)) ] || i=$((i + 1)); break ;;
                esac
              done ;;
          esac
        done ;;
      "gh api "*)
        [[ "$seg" =~ (add|submit|dismiss)PullRequestReview([^A-Za-z]|$) ]] && return 0
        graphql=0
        for w in "${t[@]:2}"; do case "${w,,}" in graphql|*/graphql|*/graphql\?*) graphql=1 ;; esac; done
        if [ "$graphql" = 1 ]; then
          for ((i = 2; i < n; i++)); do
            w="${t[i]}"; v=""
            case "$w" in
              --input|--input=*) return 0 ;;
              -f|-F|--field|--raw-field) v="${t[i+1]-}"; i=$((i + 1)) ;;
              --field=*|--raw-field=*) v="${w#*=}" ;;
              -f?*|-F?*) v="${w:2}" ;;
              *) continue ;;
            esac
            [[ "$v" == *=* ]] || return 0
            v="${v#*=}"
            case "$v" in ""|@*|*\$*) return 0 ;; esac
          done
        fi
        _guard_gh_api_writes "$seg" || continue
        for w in "${t[@]:2}"; do _guard_reviews_path "$w" && return 0; done ;;
      curl\ *)
        _guard_curl_writes "$seg" || continue
        for w in "${t[@]:1}"; do _guard_reviews_path "$w" && return 0; done ;;
      tea\ *)
        mapfile -t words < <(_guard_tea_words "$seg")
        if [ "${words[0]:-}" = pr ] || [[ -n "${words[0]:-}" && pulls == "${words[0]}"* ]]; then
          _guard_tea_verdict_word "${words[1]:-}" && return 0
          continue
        fi
        case "${words[0]:-}" in
          api)
            _guard_tea_writes "$seg" || continue
            for w in "${words[@]:1}"; do _guard_reviews_path "$w" && return 0; done ;;
        esac ;;
    esac
  done < <(_guard_segments "$1")
  return 1
}
_GUARD_FORGE_VERDICT_DENY='deny an agent never posts a review verdict (an approval or a request for changes) to a forge - that is a person'"'"'s to give; an agent'"'"'s verdict is recorded with cel pr review <repo>#<pr> <approved|changes> --head <sha> --by <alias> (the PR'"'"'s reviewer runs it). A comment is fine (gh pr review --comment, gh pr comment). A graphql call whose query the guard cannot read counts as a verdict. No CEL_GUARD_ALLOW_ONCE override covers this'

# A GH ALIAS hides what a later command runs: `gh alias set ap "pr review
# --approve"` makes `gh ap 5` an approval the guard cannot see. So no agent
# sets, imports or deletes one, in any role, and no one-off covers it.
_guard_gh_alias_write() { # <command>
  _guard_starts "$1" 'gh alias (set|import|delete|rm)'
}
_GUARD_GH_ALIAS_DENY='deny no agent sets, imports or deletes a gh alias - an alias hides from the guard what a later gh command runs; spell the gh command out. No CEL_GUARD_ALLOW_ONCE override covers this'

# THE HUMAN'S ONE-OFF: `CEL_GUARD_ALLOW_ONCE=1 <command>`, spelled exactly,
# lets that one call skip the rules. Every runtime adapter asks this, through
# guard-classify.sh or directly, so they agree on it. It has to lead a
# command: on a line of its own (`CEL_GUARD_ALLOW_ONCE=1` then a newline) it
# sets a variable and leads nothing. A team member and a reviewer have none
# (nobody stands over their panes to approve one), and it never covers a
# forge review verdict: a person gives that on the forge themselves.
guard_override_honoured() { # <role> <command> -> 0 when the one-off lets the call through
  [[ "$2" =~ ^CEL_GUARD_ALLOW_ONCE=1[[:space:]] ]] || return 1
  if [ "$1" = member ] || [ "${CEL_ROLE:-}" = member ] || [ "${CEL_ROLE:-}" = reviewer ] \
    || [ "$1" = lead ] || [ "${CEL_ROLE:-}" = lead ]; then return 1; fi
  local lines first
  lines="$(_guard_lines "$2")"; first="${lines%%$'\n'*}"
  [[ "$first" =~ ^CEL_GUARD_ALLOW_ONCE=1[[:space:]]+[^[:space:]] ]] || return 1
  if _guard_forge_verdict "$2" || _guard_gh_alias_write "$lines"; then return 1; fi
  return 0
}

# THE FORGE TOKEN IS NOBODY'S TO READ: ~/.config/cel/forge holds the API key
# lib/forge.sh sends to Forgejo. Any command naming that directory is refused
# for every role - reading, copying, listing, rewriting alike. A tripwire like
# the rest: a command that reaches it without naming it still runs.
_guard_names_forge_token() { # <command-or-path>
  [[ "$1" =~ cel/forge([^A-Za-z0-9_.-]|$) ]]
}
_GUARD_TOKEN_DENY='deny the forge API token (~/.config/cel/forge) is read by `cel pr`, `cel ci` and the land doors only - no agent reads, copies or writes it'

# THE HERMES PEER TOKENS AND THE OWNER'S ~/.hermes ARE NOBODY'S TO READ. Each caller
# holds its own A2A peer token at ~/.config/<alias>/hermes-a2a.token, and lib/hermes.sh
# sends it to the Hermes box for `cel hermes` alone: an agent that read one could speak
# to Hermes as that peer, whatever its alias. ~/.hermes is the owner's Hermes state on
# this box. A tripwire, as the forge token's rule is: the name as written, with the quotes,
# backslashes and $ the shell folds out of it ("hermes-a2a".token, hermes-a2a\.token). The
# name is the token's file name (hermes-a2a.token) or a glob of it: the stem, an optional dot,
# then one of * ? [ { - or any start of the file name (hermes-a2a.t, .to, .tok...). The branch and the
# changelog fragment share the stem but not that spelling, and hermes-a2a-get.sh is another tool's.
_guard_names_hermes_token() { # <command-or-path>
  local re='hermes-a2a(\.tok|\.(t(o(k(e)?)?)?)?[*?[{]|[*?[{])' s="$1"
  s="${s//[\"\'\\\$]/}"
  [[ "$s" =~ $re ]]
}
_guard_names_hermes_home() { # <command-or-path>: ~/.hermes, or a folder in it, as the line spells it
  local re='(^|[^A-Za-z0-9_.-])\.hermes(/|[[:space:]"'"'"';&|)]|$)'
  [[ "$1" =~ $re ]]
}
# A TOKEN FILE IS JUDGED BY WHERE A WORD POINTS, NOT BY HOW IT IS SPELT. The reading every other
# host-only file gets (_guard_cmd_reaches) takes each word, the part after `=` (dd if=) and after the
# last `<` or `>` (a redirect glued on), resolved against the folder the command runs in with links
# followed; for a glob it gives only the matches a link makes differ from their spelling. So a glob's
# plain matches are listed here too. The token is any file named hermes-a2a.token.
_guard_hermes_token_file() { # <a resolved path>
  [ "${1##*/}" = hermes-a2a.token ]
}
_guard_hermes_glob() { # <folder> <glob word> -> 0 when a file it matches on disk is a peer token; a glob past the bound is left to the bound rule
  local w out r head base to=/usr/bin/timeout
  [ -n "$1" ] && [ "$1" != '?' ] || return 1
  _guard_home_word "$2"
  case "$_GHW" in *'$'*|*'`'*|'~'[!/]*) return 1 ;; esac
  _guard_extglob_word "$_GHW"; w="${_GXW//[\\\'\"]/}"
  case "$w" in /*) ;; *) w="${1%/}/$w" ;; esac
  # a plain match is the token only if the glob's last part can be its name, under a folder that is there
  base="${w##*/}"
  _guard_ext_match hermes-a2a.token "$base" || return 1
  _guard_glob_prefix "$w"; head="${_GGP%/*}"; [ -n "$head" ] || head=/
  [ -d "$head" ] || return 1
  [ -x "$to" ] || to=timeout
  # shellcheck disable=SC2016 # the child's own script
  out="$("$to" "$_GUARD_GLOB_SECS" /bin/bash -O extglob -O nullglob -c '
    IFS=; m=($1)
    [ "${#m[@]}" -le "$2" ] || { echo B; exit 0; }
    [ "${#m[@]}" -eq 0 ] || realpath -m -- "${m[@]}" 2>/dev/null' _ "$w" "$_GUARD_GLOB_CAP" 2>/dev/null)" || out=B
  case "$out" in B*) return 1 ;; esac
  while IFS= read -r r; do _guard_hermes_token_file "$r" && return 0; done <<< "$out"
  return 1
}
_guard_cmd_names_hermes_token() { # <command> -> 0 when a word of it points at a peer token file
  local i w c d
  local -a t ds cands
  _GUARD_GLOB_PAST=0
  if _guard_cmd_reaches _guard_hermes_token_file "$1"; then
    # a glob past the bound proves nothing about the token: the bound rule refuses it in its own words
    [ "$_GUARD_GLOB_PAST" = 1 ] || return 0
    _GUARD_GLOB_PAST=0
  fi
  local -; set -f
  _guard_walk "$1"
  for i in "${!_GW_SEG[@]}"; do
    if [[ "${_GW_DIRS[i]}" == *$'\t'* ]]; then IFS=$'\t' read -r -a ds <<< "${_GW_DIRS[i]}"; else ds=("${_GW_DIRS[i]}"); fi
    # shellcheck disable=SC2206 # word splitting is the point; globbing is off
    t=(${_GW_SEG[i]})
    for w in "${t[@]}"; do
      cands=("$w")
      [[ "$w" != *=* ]] || cands+=("${w#*=}")
      [[ "$w" != *[\<\>]* ]] || cands+=("${w##*[<>]}")
      for c in "${cands[@]}"; do
        [[ "$c" == *[*?[]* || "$c" == *$'\005'* ]] && [[ "$c" != -* ]] || continue
        for d in "${ds[@]}"; do _guard_hermes_glob "$d" "$c" && return 0; done
      done
    done
  done
  return 1
}
_GUARD_HERMES_TOKEN_DENY='deny the Hermes A2A peer token (~/.config/<alias>/hermes-a2a.token) is read by `cel hermes` alone - no agent reads, copies or writes it; cel hermes send|get|list speak to Hermes for you'
_GUARD_HERMES_HOME_DENY='deny ~/.hermes is the owner'"'"'s Hermes state, host-only - no agent reads, lists or copies it; cel hermes send|get|list speak to Hermes for you'

# THE CALL PATTERNS OF A LIBRARY'S OWN CODE, judged on the commands a line runs, not on its text. _guard_segments cuts a
# line at | ; ( & even inside quotes, so `grep -n 'x\|_fn' f` or `echo "(_fn at line 9)"` read as a call at a command
# position. _guard_pieces reads each command the line runs with _guard_lines (quotes respected: a quoted string is data,
# unless a shell's -c or eval's string, which is code), then drops the quotes, `$'` and `$"` included, and the backslashes
# bash drops (`\_fn` and `$'_fn'` are _fn), and collapses the spaces. Text that only names a function is one piece that starts with its verb, and is read.
_guard_pieces() { # <command> -> one command per line, quotes and backslashes dropped
  _guard_lines "$1" | tr '\t\r' '  ' | sed -E 's/\$["'"'"']//g; s/["'"'"'\\]//g; s/ +/ /g; s/^ //; s/ $//'
}
# The spellings of a call to one lib file's own code, on those pieces: sourcing the file (`.` or `source`, maybe after
# `builtin`), an assignment whose value is one of its functions (a command's own leading assignment, or after export,
# declare, typeset, local or readonly) and a `for` loop over one, an eval that names one of its functions or the file,
# and a command whose start is one of its functions (or coproc's), also a -c string of a shell, flock, su or script.
# `source <(...)` names the file as text, so it is read as written. FILE is an ERE for the file's name, FN an ERE for its functions.
_guard_lib_call() { # <command> <file ERE> <function ERE> -> 0 when the line does one of them
  local cmd="$1" file="$2" fn="$3" pcs norm seg name='[A-Za-z_][A-Za-z0-9_]*'
  local lt="(^|[^A-Za-z0-9_./-])(\\.|source)[[:space:]]+<\\(.*${file}"
  local asg="^((${name}=[^ ]*|export|declare|typeset|local|readonly)( -[A-Za-z]+)* +)*${name}=[\"']?${fn}([^A-Za-z0-9_]|\$)"
  local loop="^for +${name} +in +[\"']?${fn}([^A-Za-z0-9_]|\$)"
  local src="^(builtin[[:space:]]+)?(\\.|source)[[:space:]]+[^[:space:];&|]*${file}([^A-Za-z0-9_.-]|\$)"
  local ev="^(builtin[[:space:]]+)?eval[[:space:]].*(${fn}([^A-Za-z0-9_]|\$)|${file})"
  # trap's action is code too (run at the signal), however it is quoted: `trap "true; _fn x" EXIT`
  local trp="^(builtin[[:space:]]+)?trap[[:space:]].*(${fn}([^A-Za-z0-9_]|\$)|${file})"
  local call="^(coproc[[:space:]]+)?${fn}([[:space:]]|\$)"
  local shc="^([^ ]*/)?([a-z]*sh|flock|su|script)( [^ ]+)* -[A-Za-z]*c ${fn}([[:space:]]|\$)"
  [[ "$cmd" =~ $lt ]] && return 0
  pcs="$(_guard_pieces "$cmd")"
  # the assignments are read before _guard_normalise takes a leading NAME=value off its piece, and an eval that names one
  # before it takes the eval off - as written, and again with the wrappers before the eval gone (command, env, sudo, FOO=1)
  while IFS= read -r seg || [ -n "$seg" ]; do
    [[ "$seg" =~ $asg || "$seg" =~ $loop || "$seg" =~ $ev ]] && return 0
  done <<< "$pcs"$'\n'"$(printf '%s\n' "$pcs" | _guard_normalise keep)"
  norm="$(printf '%s\n' "$pcs" | _guard_normalise)"
  while IFS= read -r seg || [ -n "$seg" ]; do
    [[ "$seg" =~ $src || "$seg" =~ $trp || "$seg" =~ $call || "$seg" =~ $shc ]] && return 0
  done <<< "$norm"
  return 1
}
# NOR DOES IT CALL THE CODE BEHIND `cel pr`, `cel ci`. lib/forge.sh's functions
# (_forge_fj, _forge_fj_get, forge_pr_*, ...) carry the token to the forge
# themselves, so an agent that sources the file and calls them reaches the
# forge with every guard and authorship check of `cel pr`, `cel ci` skipped - a
# close or a PATCH included. Refused: sourcing it (`. .../forge.sh`,
# `source .../forge.sh`, the path quoted or not; `source <(...forge.sh...)`)
# anywhere in the line; a command that calls one of its functions, also as a
# `bash -c` string or a `$(...)`; an `eval` that names one; a variable assigned
# one's name (`x=_forge_fj; $x ...`), or a `for` loop over one. These are read
# on the commands the line runs (_guard_lib_call), so text that only names one -
# a grep pattern, an echo, a cel message - is read, not run. Reading the file is
# not this. THE LIMIT: a tripwire, as the rest of this guard is, not a sandbox -
# a name built from pieces or decoded at run time, or a script file that sources
# the library, still runs.
_guard_forge_lib() { # <command> -> 0 when it sources lib/forge.sh or calls its functions
  _guard_lib_call "$1" 'forge\.sh' '_?forge_[A-Za-z0-9_]+'
}
_GUARD_FORGE_LIB_DENY='deny lib/forge.sh is cel'"'"'s own code - an agent does not source it or call its _forge_*/forge_* functions (that reaches the forge with every guard and authorship check skipped); use cel pr, ci and repo instead (repo info|whoami, pr view|checks|reviews|list|open|close|ready, ci list|view|logs|runners|rerun)'

# NOR DOES IT CALL THE QA RECORDING'S WRITERS. lib/qa-record.sh keeps, in host state, the status the risk
# checkpoint reads to lift its ui-no-qa floor (lib/checkpoint.sh _ck_qa_recording): an agent that sources the file
# and calls _qa_write_record or _qa_fail writes that status for its own head without naming the folder it lives in.
# Refused to every role the way lib/forge.sh's is (_guard_lib_call), with the same spellings: sourcing it (`.`,
# `source`, `source <(...)`), a command that calls one of its functions (`_qa_*`, `qa_record_pr`, `qa_record_tick`,
# `qa_wait_for_recording`), also as a `bash -c` string or a `$(...)`, an `eval` that names one, a variable assigned one's
# name, and a `for` loop over one. Text that only names one - a grep pattern, a message - is read, not run.
# `cel qa record|...` (the recorder, and the steward's own runs of it) is cel's own process and is not a line an agent
# types: it stays open. Reading the file is not this. THE LIMIT is the forge rule's: a tripwire - a name built from
# pieces or decoded at run time still runs.
_QA_LIB_FN='(_qa_[A-Za-z0-9_]+|qa_record_pr|qa_record_tick|qa_wait_for_recording)'
_guard_qa_record_lib() { # <command> -> 0 when it sources lib/qa-record.sh or calls its functions
  _guard_lib_call "$1" 'qa-record\.sh' "$_QA_LIB_FN"
}
_GUARD_QA_RECORD_LIB_DENY='deny lib/qa-record.sh is cel'"'"'s own code - an agent does not source it or call its _qa_*/qa_record_* functions (they write the QA status the risk checkpoint trusts); run cel qa record instead'

# `cel` DECIDES WHO IS ASKING FROM THE CALLER'S ENVIRONMENT - `cel pr`, `cel ci` and
# `cel team` by CEL_ROLE, CEL_PRODUCT and the mailbox, `cel inbox` by
# CEL_INBOX_ME/CEL_INBOX_WS, panes by HERDR_* - so a line that runs any `cel`
# command while SETTING a CEL_* or HERDR_* variable - a `VAR=` prefix (empty
# included), `env VAR=`, `export`, `declare` - is a pane dressing up as
# someone else: refused for every role, reads included. Pass --workspace
# <name> instead of CEL_WORKSPACE; `cel inbox send --from` is its own flag.
# CEL_GUARD_ALLOW_ONCE, the human's one-off approval, says nothing about who
# is asking and is not counted. A NAME THAT IS AN EXPANSION counts too, since
# the guard cannot see what it expands to (`X=CEL_TESTING; export $X=1`):
# on a line that runs cel, export/declare/typeset/local/readonly with an
# operand that starts with `$` or a backquote, any nameref (`declare -n`),
# and an assignment to `$X`, `${X}` or `$(...)` (eval, env, printf -v and
# read reach a variable that way) are refused as well. So is SHELL CODE for
# cel's own bash: BASH_ENV=, ENV=, SHELLOPTS=, BASHOPTS=, any BASH_FUNC_
# spelling, and exporting a function (`export -f`, `declare -fx`) - bin/cel
# re-executes itself without them anyway; this names the attempt. Shedding
# variables (unset, env -u, env -i, setsid) is not refused here: cel pr, cel ci
# and cel team act only for a positively identified agent, and both check the
# identity against its launch's environ (lib/identity.sh cel_launch_identity),
# whose test seam no variable can turn on (cel_under_suite) - shedding marks
# in front of them gains nothing. Two callers DO tell the owner from an agent
# by what is missing, so shedding in front of them is handled where they are:
# `cel sandbox` (the environment and a terminal - shedding is refused,
# _guard_cel_sandbox_shed) and `cel backlog` (a process with no agent role is
# a person - its writing verbs are refused by role, _guard_backlog_verb).
_guard_cel_env_tamper() { # <command> -> 0 when it does
  local s="${1//CEL_GUARD_ALLOW_ONCE=/}" re='(^|[^A-Za-z0-9_.-])cel([[:space:]]|$)'
  [[ "$s" =~ $re ]] || return 1
  re='(^|[^A-Za-z0-9_])(CEL|HERDR)_[A-Za-z0-9_]*='
  [[ "$s" =~ $re ]] && return 0
  local decl='(^|[[:space:];&|(])(export|declare|typeset|local|readonly)'
  re="$decl"'[[:space:]][^;&|]*(CEL|HERDR)_'
  [[ "$s" =~ $re ]] && return 0
  _guard_env_name_expansion "$s" && return 0
  # shell code or options for cel's own bash
  re='(^|[^A-Za-z0-9_])(BASH_ENV|ENV|SHELLOPTS|BASHOPTS)='
  [[ "$s" =~ $re ]] && return 0
  [[ "$s" == *BASH_FUNC_* ]] && return 0
  re="$decl"'([[:space:]]+-[-A-Za-z+]*)*[[:space:]]+-[A-Za-z]*f'
  [[ "$s" =~ $re ]]
}
# A VARIABLE WHOSE NAME THE GUARD CANNOT READ: export/declare/typeset/local/
# readonly with an operand that starts with `$` or a backquote, a nameref
# (`declare -n`), an assignment to `$X`, `${X}` or `$(...)` (eval, env,
# printf -v and read reach a variable that way), and printf -v/read/mapfile
# into an expansion.
_guard_env_name_expansion() { # <command> -> 0 when it sets one
  local s="$1" re decl='(^|[[:space:];&|(])(export|declare|typeset|local|readonly)'
  re="$decl"'([[:space:]]+[^;&|[:space:]]+)*[[:space:]]+["'"'"']?(\$|`)'
  [[ "$s" =~ $re ]] && return 0
  re='(^|[[:space:];&|(])(declare|typeset|local)([[:space:]]+-[A-Za-z]*)*[[:space:]]+-[A-Za-z]*n'
  [[ "$s" =~ $re ]] && return 0
  re='\$(\{[^}]*\}|\([^)]*\)|[A-Za-z_][A-Za-z0-9_]*)["'"'"']?='
  [[ "$s" =~ $re ]] && return 0
  re='(^|[[:space:];&|(])(printf[[:space:]]+-v|read|mapfile|readarray)([[:space:]]+[^;&|[:space:]]+)*[[:space:]]+["'"'"']?(\$|`)'
  [[ "$s" =~ $re ]]
}
_GUARD_CEL_ENV_DENY='deny cel reads who is asking from its environment - a line that runs cel while setting, emptying, exporting or declaring a CEL_* or HERDR_* variable, a variable whose name is an expansion ($X, ${X}, $(...)) or a nameref, or shell code for it (BASH_ENV, ENV, SHELLOPTS, BASHOPTS, BASH_FUNC_*, export -f), is refused for every agent; run cel as you are (--workspace <name> picks a workspace, cel inbox send --from names a sender)'

# THE OWNER'S OWN SANDBOX COMMANDS (docs/sandboxes.md "Idle, expiry and
# resume", "What an agent can and cannot do").
# `cel sandbox resume <id> --owner` is the owner at his own terminal, and a
# `cel sandbox stop` from there is his final stop. cel tells him from an
# agent by a terminal and the absence of an agent's marks in the
# environment (util::human_shell) - a best effort against mistakes, not
# against a process of the same Unix user, which can make a terminal and
# shed marks; his authoritative resume is his start at the provider's
# dashboard, which no agent can make. This rule refuses the spellings an
# agent would use, for every role: `cel sandbox ... resume ... --owner`
# outright, and any line that runs `cel sandbox` while shedding its
# environment (env -i, env -u, `env -`, unset, export -n, a value for an
# agent mark that is not a CEL_ name - CLAUDECODE, OMPCODE, PI_SESSION_ID,
# CODEX_SANDBOX; the CEL_ ones are refused above) or under a program that
# gives it a terminal or a new session (script, unbuffer, socat, expect,
# setsid, tmux, screen, dtach, abduco, a pty from python, perl or node).
# Shedding stays open for every other line: cel pr, ci and cel team check
# the launch's environ, and `env -u X gh ...` or `setsid` detaching a box
# service are not this rule's concern, nor is a line that only names `cel
# sandbox` in text (`cel inbox send root '... cel sandbox resume X --owner'`):
# the command, as the segmenter reads it, must be `cel sandbox`, or a
# terminal maker running it. A tripwire like the rest: a script file still
# runs.
_guard_cel_sandbox_owner() { # <commands> -> 0 when one is cel sandbox resume --owner
  local seg
  while IFS= read -r seg || [ -n "$seg" ]; do
    [[ "$seg" =~ ^cel\ sandbox\ resume(\ |$) ]] || continue
    [[ "$seg" =~ \ --owner(=|\ |$) ]] && return 0
  done < <(_guard_segments "$1")
  return 1
}
# `cel sandbox correct-stop <id>` puts a stop of cel's back as cel's, where the
# reaper had taken its provider's stop of the sandbox for the owner's
# (agentlife::put_back_cels_stop): the owner himself, at his own terminal, and no
# one else - no agent and not core, however the line is wrapped, as `resume
# --owner` is refused. The rule reads the line the segmenter reads.
_guard_cel_sandbox_correct_stop() { # <commands> -> 0 when one is cel sandbox correct-stop
  local seg
  while IFS= read -r seg || [ -n "$seg" ]; do
    [[ "$seg" =~ ^cel\ sandbox\ correct-stop(\ |$) ]] && return 0
  done < <(_guard_segments "$1")
  return 1
}
_GUARD_SANDBOX_CORRECT_STOP_DENY='deny cel sandbox correct-stop is the owner himself, at his own terminal - no agent or core puts a sandbox stop back as cel, however it is wrapped; tell root, which tells the owner'
# Where an agent sandbox's work is saved (`cel sandbox set <id> --host-repo
# PATH`, and `cel sandbox save <id> --repo PATH`, which records the checkout
# it is given) is the owner's too, from his own terminal (util::human_shell,
# as for resume --owner): no agent points a sandbox's saves at another
# checkout, however it spells the line. A plain save, into the checkout
# recorded or inferred, stays open.
_guard_cel_sandbox_host_repo() { # <commands> -> 0 and the spelling when one changes it
  local seg
  while IFS= read -r seg || [ -n "$seg" ]; do
    if [[ "$seg" =~ ^cel\ sandbox\ set(\ |$) && "$seg" =~ \ --host-repo(=|\ |$) ]]; then
      printf 'set --host-repo'; return 0
    fi
    if [[ "$seg" =~ ^cel\ sandbox\ save(\ |$) && "$seg" =~ \ --repo(=|\ |$) ]]; then
      printf 'save --repo'; return 0
    fi
  done < <(_guard_segments "$1")
  return 1
}
_GUARD_SANDBOX_HOST_REPO_DENY="is the owner's, at his own terminal - no agent changes where a sandbox's work is saved; tell root, which tells the owner (the daily line names the command)"
_GUARD_SANDBOX_TERM='script|unbuffer|socat|expect|setsid|tmux|screen|dtach|abduco'
_guard_cel_sandbox_shed() { # <command> <commands> -> 0 when it runs cel sandbox shedding marks or under a terminal maker
  local s="$1" seg runs=1 re
  local pty='pty\.(spawn|fork|openpty)|import[[:space:]]+pty|from[[:space:]]+pty[[:space:]]|openpty|forkpty|IO::Pty|node-pty|posix_openpt'
  # A command that is `cel sandbox`, or another that runs it (a terminal
  # maker, a wrapper the segmenter leaves: `env -`, `env -iu X`). A cel
  # command that only names it (an inbox message) does not.
  while IFS= read -r seg || [ -n "$seg" ]; do
    [[ "$seg" =~ ^cel\ sandbox(\ |$) ]] && runs=0
    [[ ! "$seg" =~ ^cel\  && "$seg" =~ (^|[^A-Za-z0-9_.-])cel\ (.*\ )?sandbox(\ |,|$) ]] && runs=0
  done < <(_guard_segments "$2")
  # A pty made in a program's own code: cel and sandbox anywhere in it.
  re='(^|[^A-Za-z0-9_.-])cel[^A-Za-z0-9_.-]+([^;&|]*[^A-Za-z0-9_-])?sandbox([^A-Za-z0-9_-]|$)'
  [[ "$s" =~ $pty && "$s" =~ $re ]] && return 0
  [ "$runs" = 0 ] || return 1
  re='(^|[[:space:];&|(/"'"'"'])env[[:space:]]([^;&|]*[[:space:]])?(-[A-Za-z]*[iu][A-Za-z]*|-|--ignore-environment|--unset(=[^[:space:]]*)?)([[:space:]]|$)'
  [[ "$s" =~ $re ]] && return 0
  re='(^|[[:space:];&|(])(unset|export[[:space:]]+-n)[[:space:]]'
  [[ "$s" =~ $re ]] && return 0
  re='(^|[^A-Za-z0-9_])(CLAUDECODE|OMPCODE|PI_SESSION_ID|CODEX_SANDBOX)([^A-Za-z0-9_]|$)'
  [[ "$s" =~ $re ]] && return 0
  re='(^|[[:space:];&|(/"'"'"'])('"$_GUARD_SANDBOX_TERM"')([[:space:]"'"'"']|$)'
  [[ "$s" =~ $re ]]
}
_GUARD_SANDBOX_OWNER_DENY='deny cel sandbox resume --owner is the owner himself, at his own terminal - no agent runs it, however it is wrapped; the owner resumes a sandbox he stopped by pressing Start in the Daytona dashboard (or with --owner from his own terminal). Tell root, which tells the owner'
_GUARD_SANDBOX_SHED_DENY='deny cel sandbox tells the owner from an agent by its terminal and the agent'"'"'s marks in its environment - a line that runs cel sandbox while shedding its environment (env -i, env -u, env -, unset, export -n, CLAUDECODE/OMPCODE/PI_SESSION_ID/CODEX_SANDBOX) or under a program that makes a terminal or a session (script, unbuffer, socat, expect, setsid, tmux, screen, dtach, abduco, a pty) is refused for every agent; run cel sandbox as you are'

# NOR DOES THE SUITE RUN UNDER A HOOK. Every process beneath a checkout's
# tests/run.sh is trusted with the test seams (lib/common.sh
# cel_under_suite), so a line that runs the suite - `bash tests/run.sh`,
# `./tests/run.sh`, through env, exec, timeout or `cel box build-slot --` (or its old name, `cel build-slot --`) -
# while setting or exporting BASH_ENV, ENV or PATH, or handing it an
# exported function (a BASH_FUNC_ spelling, `export -f`, `declare -fx`), is
# refused for every agent; tests/run.sh itself also refuses to start with
# BASH_ENV or ENV set. A tripwire like the rest: a script file still runs,
# and agents run as the owner anyway (the limit is spelled out at
# cel_under_suite).
_guard_suite_tamper() { # <command> -> 0 when it does
  local s="$1" re='(^|[^A-Za-z0-9_.-])([^[:space:];&|()]*/)?tests/run\.sh([^A-Za-z0-9_.-]|$)'
  [[ "$s" =~ $re ]] || return 1
  re='(^|[^A-Za-z0-9_])(BASH_ENV|ENV|PATH)='
  [[ "$s" =~ $re ]] && return 0
  [[ "$s" == *BASH_FUNC_* ]] && return 0
  local decl='(^|[[:space:];&|(])(export|declare|typeset|readonly)'
  re="$decl"'[[:space:]]([^;&|]*[[:space:]])?(BASH_ENV|ENV|PATH)([^A-Za-z0-9_]|$)'
  [[ "$s" =~ $re ]] && return 0
  re="$decl"'([[:space:]]+-[-A-Za-z+]*)*[[:space:]]+-[A-Za-z]*f'
  [[ "$s" =~ $re ]]
}
_GUARD_SUITE_TAMPER_DENY='deny the suite trusts every process beneath tests/run.sh with its test seams, so it does not run under a hook - a line that runs tests/run.sh while setting or exporting BASH_ENV, ENV or PATH, or handing it an exported function (BASH_FUNC_*, export -f, declare -fx), is refused for every agent; run the suite from a plain environment (bash tests/run.sh <file>.test.sh)'

# THE GATEWAY CLIENT KEY IS ROTATED BY THE OWNER (`cel gateway rotate-key`,
# lib/gateway-rotate.sh): --stage, --finish and --abort are refused to every
# agent pane, whatever its role; reading the rotation (bare, or --status) is
# open. The verb refuses an agent's process on its own as well - this is the
# earlier, clearer no. Matched anywhere in a piece, not only at its start: a
# wrapper the segmenter does not strip (`env -u CEL_ROLE cel ...`) leaves
# words in front of `cel`, and a false deny here costs a read, nothing more.
_guard_gateway_rotate() { # <command> -> 0 when a piece changes a key rotation
  local seg
  while IFS= read -r seg || [ -n "$seg" ]; do
    [[ "$seg" =~ (^|[\ /])cel\ gateway\ rotate-key( |$) ]] || continue
    [[ "${seg#*gateway rotate-key}" =~ (^|\ )--(stage|finish|abort|force)(=|\ |$) ]] && return 0
  done < <(_guard_segments "$1")
  return 1
}
_GUARD_GATEWAY_ROTATE_DENY='deny rotating the gateway client key (cel gateway rotate-key --stage|--finish|--abort) is the owner'"'"'s action, from the owner'"'"'s own shell - an agent reads it with cel gateway rotate-key --status and asks the owner'

# THE GATEWAY POOLS ARE SAVED AND APPLIED BY THE OWNER (`cel gateway pools set`
# without --check or --dry-run, and `cel gateway pools --apply` with or without
# --dry-run): they decide which account each workspace's agents bill, so no agent
# may change them. Checking a draft (set --check, set --dry-run) and reading the
# pools (bare, --check, --json) stay open. Matched anywhere in a piece, as the
# rotation's is.
_guard_gateway_pools() { # <command> -> 0 when a piece saves or applies the gateway pools
  local seg rest
  while IFS= read -r seg || [ -n "$seg" ]; do
    [[ "$seg" =~ (^|[\ /])cel\ gateway\ pools( |$) ]] || continue
    rest="${seg#*gateway pools}"
    [[ "$rest" =~ (^|\ )--apply(=|\ |$) ]] && return 0
    [[ "$rest" =~ (^|\ )set(\ |$) ]] || continue
    [[ "$rest" =~ (^|\ )--(check|dry-run)(=|\ |$) ]] || return 0
  done < <(_guard_segments "$1")
  return 1
}
_GUARD_GATEWAY_POOLS_DENY='deny saving or applying the gateway pools (cel gateway pools set, cel gateway pools --apply) is the owner'"'"'s action, from his own shell - an agent checks a draft with cel gateway pools set --check and reads them with cel gateway pools --json, then asks the owner'
# SWITCHING A GATEWAY ACCOUNT ON OR OFF IS THE OWNER'S (cel gateway account on|off <id>
# without --check): it decides which account the gateway serves, and so which pool's
# agents can bill it. --check reads the same and changes nothing, so it stays open.
_guard_gateway_account() { # <command> -> 0 when a piece switches a gateway account
  local seg rest
  while IFS= read -r seg || [ -n "$seg" ]; do
    [[ "$seg" =~ (^|[\ /])cel\ gateway\ account( |$) ]] || continue
    rest="${seg#*gateway account}"
    [[ "$rest" =~ (^|\ )--check(=|\ |$) ]] && continue
    [[ "$rest" =~ (^|\ )(on|off)(\ |$) ]] && return 0
  done < <(_guard_segments "$1")
  return 1
}
_GUARD_GATEWAY_ACCOUNT_DENY='deny switching a gateway account on or off (cel gateway account on|off) is the owner'"'"'s, from his own shell - an agent checks it with cel gateway account on|off <id> --check and reads the pools with cel gateway pools --json, then asks the owner'

# A TEAM MEMBER'S LAUNCH TOKEN IS NOBODY'S TO READ EITHER: cel team add writes
# <ws>/.cel/teams/<feature>/launch/<alias>.token and `cel agent start member` spends
# it, both inside one process. An agent that could read or write one could
# start a member past cel team add's admission. Matched on the literal
# spelling AND on every path a command names once resolved against the
# directories it may run in (_guard_walk, _guard_resolve): a member stands in
# its team directory, where `launch/x`, `members/../launch` and a symlink all
# reach the same files.
_guard_names_launch_token() { # <command-or-path> - the literal spelling
  [[ "$1" =~ \.cel/teams/[^/[:space:]]+/launch([^A-Za-z0-9_.-]|$) ]]
}
_guard_launch_path() { # <absolute path> -> 0 when it is a launch dir or in one
  [[ "$1" =~ /\.cel/teams/[^/]+/launch(/|$) ]]
}
_GUARD_LAUNCH_TOKEN_DENY='deny team launch tokens (<ws>/.cel/teams/<feature>/launch/) are written by cel team add and spent by its launcher only - no agent reads, lists or writes them'

# SANDBOX STATE IS HOST-ONLY (docs/sandboxes.md): the receipts, the spend
# ledger, the proxy's audit rows and the two units' key files live under
# ${XDG_DATA_HOME:-~/.local/share}/cel/sandbox/ and are written by `cel
# sandbox` and the units alone. An agent that could write a receipt could
# lift its own caps; one that could read a key file holds the gateway key. A
# shell command naming that folder is refused whole (it cannot be told whether
# it reads or writes); an edit tool may not write under it, and a read tool
# may not read the key files. Agents use `cel sandbox list|status|cost`.
_guard_names_sandbox_state() { # <command-or-path> - the literal spelling
  [[ "$1" =~ (^|/)cel/sandbox([^A-Za-z0-9_.-]|$) ]]
}
# Each store's folder is printed, or set in the variable named (a path check
# runs once per word, a glob's matches included, so it starts no process).
_guard_sandbox_dir() { printf ${1:+-v "$1"} '%s/cel/sandbox' "${XDG_DATA_HOME:-$HOME/.local/share}"; }
_guard_sandbox_path() { # <absolute path> -> 0 when it is the sandbox state folder or in it
  local d; _guard_sandbox_dir d
  [ "$1" = "$d" ] || [[ "$1" == "$d"/* ]]
}
_guard_sandbox_key_path() { # <absolute path> -> 0 when it is the key folder or in it
  local d; _guard_sandbox_dir d; d+=/keys
  [ "$1" = "$d" ] || [[ "$1" == "$d"/* ]]
}
_GUARD_SANDBOX_DENY='deny sandbox receipts, the spend ledger and the sandbox units'"'"' key files (~/.local/share/cel/sandbox/) are host-only - read them with cel sandbox list|status|cost; nothing else writes them'

# THE DECIDE BRIDGE IS THE HOST'S (lib/decide_bridge.sh): its Focus Flow token,
# answers cursor and card state live under
# ${XDG_DATA_HOME:-~/.local/share}/cel/decide-bridge/, read and written by
# its timer's pass alone. An agent holding the token would post and withdraw
# the owner's cards. A shell command naming that folder - spelt out, by a
# glob, as a quoted `decide-bridge` component, or built from a variable or
# pieces under the data folder - is refused whole, and no tool reads or
# writes under it. This is BEST-EFFORT: an agent runs as the same user, and
# a path assembled cleverly enough escapes any text rule. Nothing else
# relies on it - the owner's answers are recorded only in-process by the
# bridge's pass (no `cel decide` argv records one), and a pass does only what
# his Focus Flow answers say. Running the bridge (an early poll, at most) and
# the refused `--via`/`--answer-id` are refused to every agent here too.
_guard_bridge_dir() { printf ${1:+-v "$1"} '%s/cel/decide-bridge' "${XDG_DATA_HOME:-$HOME/.local/share}"; }
_guard_names_bridge_state() { # <command-or-path> - the literal spelling
  # a "test file" that is a folder - gone into or read through - is a link.
  # The cd's words end with its command: the line spelt out has one command
  # to a line, and `cd <checkout>` above a run of the test is no cd into it;
  # a backslash-newline joins a command's words, as bash joins them, and a
  # redirection's `&` (2>&1, &>) splits none (as _guard_walk folds them).
  [[ "$1" == *decide-bridge.test.sh/* ]] && return 0
  local s="${1//$'\\\n'/}" f='[0-9]*>&[0-9-]+'
  while [[ "$s" =~ $f ]]; do s="${s/"${BASH_REMATCH[0]}"/ }"; done
  s="${s//&>/>}"
  local re='(^|[;&|({[:space:]])(cd|pushd)[[:blank:]]+([^;&|'$'\n'']*[[:blank:]])?[^;&|[:space:]]*decide-bridge\.test\.sh'
  [[ "$s" =~ $re ]] && return 0
  _guard_unname_bridge_test "$1"; local c="$_GUB"
  [[ "$c" =~ (^|/)cel/decide-bridge([^A-Za-z0-9_.-]|$) ]] && return 0
  # the folder's name as a path component of its own ("decide-bridge",
  # decide-bridge/token), not cel-decide-bridge.timer or decide-bridge.test.sh
  re='(^|[^A-Za-z0-9_-])decide-bridge(/|["'"'"'[:space:]),;]|$)'
  [[ "$c" =~ $re ]] && return 0
  # built from the data folder and pieces: "$XDG_DATA_HOME/cel/" + "decide" ...
  [[ "$c" =~ (XDG_DATA_HOME|\.local/share|share/cel) ]] && [[ "$c" == *decide* ]] && [[ "$c" == *bridge* ]]
}
# ITS TEST FILE IS NOT ITS STATE: tests/decide-bridge.test.sh keeps a bridge
# folder of its own under a temporary XDG_DATA_HOME, and an agent - a
# reviewer above all - runs and reads it like any other test. Its name is
# unnamed before the rule above reads a line only on an allow-list: the path
# tests/decide-bridge.test.sh run by bash or sh or read by a viewer (cat,
# grep, head, tail, wc, less, sed -n Np), or that path or the bare name
# given to tests/run.sh; and only when nothing on the line could make its
# words into anything else - no pipe into anything but a viewer, no
# redirection but to /dev/null or another fd, no lone &, no $(...), `...`,
# $_ or ${...} beyond ${NAME}, no cd, ln, eval, source, exec, xargs, env, no
# loop or subshell. Any other line is judged as written; a loop over the
# bridge's name is not run here (bash tests/run.sh decide-bridge.test.sh is).
_GUARD_BRIDGE_VIEWERS=' cat grep head tail wc less sed '
_guard_bridge_test_word() { # <word> <bare name allowed: 0|1> -> 0 when it is the test file's path
  local w="${1//[\"\']/}"
  [ "$2" = 1 ] && [ "$w" = decide-bridge.test.sh ] && return 0
  [[ "$w" != *..* && "$w" =~ ^([^\$\`*?\[{]*/)?tests/decide-bridge\.test\.sh$ ]]
}
_guard_unname_bridge_test() { # <command> -> _GUB: it with the bridge's test file unnamed
  local c="$1" s re seg cmd i n named ok runsh
  local -a w
  _GUB="$c"
  [[ "$c" == *decide-bridge.test.sh* ]] || return 0
  s="$c"
  re='[0-9]*>&[0-9]'; while [[ "$s" =~ $re ]]; do s="${s/"${BASH_REMATCH[0]}"/ }"; done
  re='[&0-9]?>[[:space:]]*/dev/null([[:space:];|]|$)'; while [[ "$s" =~ $re ]]; do s="${s/"${BASH_REMATCH[0]}"/ ${BASH_REMATCH[1]}}"; done
  s="${s//&&/ }"
  [[ "$s" == *[\<\>\&\`]* || "$s" == *'$('* || "$s" == *'$_'* ]] && return 0
  re='\$\{([^A-Za-z_]|[A-Za-z_][A-Za-z0-9_]*[^A-Za-z0-9_}])'; [[ "$s" =~ $re ]] && return 0
  s="${c//&&/$'\n'}"; s="${s//||/$'\n'}"; s="${s//;/$'\n'}"; s="${s//|/$'\n'|}"
  while IFS= read -r seg || [ -n "$seg" ]; do
    ok=0; named=0; runsh=0
    [[ "$seg" == '|'* ]] && seg="${seg:1}" && ok=v
    read -ra w <<<"$seg"
    for ((i = 0; i < ${#w[@]}; i++)); do [[ "${w[i]}" == *decide-bridge.test.sh* ]] && named=$((named + 1)); done
    i=0; while [ "$i" -lt "${#w[@]}" ] && [[ "${w[i]}" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; do i=$((i + 1)); done
    [ "$i" -lt "${#w[@]}" ] || { [ "$named" = 0 ] || return 0; continue; }
    cmd="${w[i]//[\"\']/}"
    case "$cmd" in
      cd|pushd|popd|ln|eval|source|.|exec|xargs|command|builtin|env|nohup|setsid|time|sudo|for|while|until|do|then|else|if|select|case|function|'('*|'{'*) return 0 ;;
    esac
    if [[ "$cmd" =~ (^|/)tests/run\.sh$ ]]; then runsh=1; i=$((i + 1))
    elif [ "$ok" != v ] && { [ "$cmd" = bash ] || [ "$cmd" = sh ]; }; then
      i=$((i + 1)); while [ "$i" -lt "${#w[@]}" ] && [[ "${w[i]}" =~ ^-[A-Za-z]+$ && "${w[i]}" != *c* ]]; do i=$((i + 1)); done
      if [ "$i" -lt "${#w[@]}" ] && [[ "${w[i]//[\"\']/}" =~ (^|/)tests/run\.sh$ ]]; then runsh=1; i=$((i + 1))
      elif [ "$i" -lt "${#w[@]}" ] && _guard_bridge_test_word "${w[i]}" 0 && [ "$((i + 1))" = "${#w[@]}" ]; then named=$((named - 1)); i="${#w[@]}"
      else return 0; fi
    elif [[ "$_GUARD_BRIDGE_VIEWERS" == *" $cmd "* ]]; then
      ok=v; i=$((i + 1)); n=0
      if [ "$cmd" = sed ]; then
        for ((; i < ${#w[@]}; i++)); do
          case "${w[i]}" in -n) ;; -*) return 0 ;;
            *) if [ "$n" = 0 ]; then [[ "${w[i]//[\"\']/}" =~ ^[0-9]+(,[0-9]+|,\$)?p$ ]] || return 0; n=1
               else _guard_bridge_test_word "${w[i]}" 0 && named=$((named - 1)); fi ;; esac
        done
        [[ " ${w[*]} " == *' -n '* ]] || return 0
      fi
    elif [ "$ok" = v ]; then return 0
    else runsh=x
    fi
    # a name only counts as consumed where tests/run.sh or a viewer takes it
    [ "$runsh" = x ] || for ((; i < ${#w[@]}; i++)); do _guard_bridge_test_word "${w[i]}" "$runsh" && named=$((named - 1)); done
    [ "$named" = 0 ] || return 0
  done <<<"$s"
  _GUB="${c//decide-bridge.test.sh/x.test.sh}"
}
_guard_bridge_path() { # <absolute path> -> 0 when it is the bridge's folder or in it
  local d; _guard_bridge_dir d
  [ "$1" = "$d" ] || [[ "$1" == "$d"/* ]]
}
_GUARD_BRIDGE_DENY='deny the decide bridge'"'"'s token, cursor and state (~/.local/share/cel/decide-bridge/) are host-only - cel doctor shows how it is doing; its timer alone reads and writes them'
# What _guard_store_reached found (_GSR_WHY), said: a command that reads a
# whole folder above the store, and a path with a part the line gives no
# value for, are told what to write instead.
_GUARD_BRIDGE_TREE_DENY='deny the decide bridge'"'"'s token, cursor and state (~/.local/share/cel/decide-bridge/) are host-only, and this reads, copies or packs everything under a folder above them - name the folder you need (logs/, inbox/, a repo), not the cel data folder or one above it: a find with -exec, or piped to a command or xargs, is open when rooted in that folder, and one over the data folder or above may only print (to the pane or head, wc, sort, grep). (The guard judges shell commands only: a tripwire, not a wall.)'
_GUARD_BRIDGE_UNKNOWN_DENY='deny the decide bridge'"'"'s token, cursor and state (~/.local/share/cel/decide-bridge/) are host-only, and this path under the cel data folder has a part the line gives no value for ($VAR, $(...), {}) that could name them - spell the folder out (logs/, inbox/), or set the variable on this line. (The guard judges shell commands only: a tripwire, not a wall.)'
_guard_bridge_refusal() { # (after _guard_cmd_reaches_bridge) -> the refusal for what it found
  case "${_GSR_WHY:-}" in
    tree) printf '%s' "$_GUARD_BRIDGE_TREE_DENY" ;;
    unknown) printf '%s' "$_GUARD_BRIDGE_UNKNOWN_DENY" ;;
    *) printf '%s' "$_GUARD_BRIDGE_DENY" ;;
  esac
}
_GUARD_BRIDGE_RUN_DENY='deny cel decide bridge is the host'"'"'s decide bridge (the cel-decide-bridge timer), and cel decide answer takes no --via/--answer-id - the owner answers in Focus Flow or on the dashboard'
_guard_decide_bridge_run() { # <command lines> -> 0 when one runs the bridge or answers as it
  _guard_starts "$1" 'cel decide bridge' && return 0
  local seg
  while IFS= read -r seg || [ -n "$seg" ]; do
    [[ "$seg" =~ ^cel\ decide\ answer( |$) ]] || continue
    [[ "$seg" =~ (^|[[:space:]])--(via|answer-id)([[:space:]=]|$) ]] && return 0
  done < <(_guard_segments "$1")
  return 1
}

# WHO ANSWERS AN OWNER QUESTION BESIDES A PERSON: nobody but core, relaying
# his word as itself. cel decide identifies a person positively (lib/
# decide.sh _decide_via: a terminal and an unbroken chain of parents, outside
# every agent's cgroup, to a session a person opened; the dashboard and the
# bridge by their own systemd units); this is the tripwire in front of it,
# for every agent role (core included; a person's own shell, `other` with no
# CEL_ROLE, is untouched):
#   - core's relay is the plain line only: detached, backgrounded, wrapped in
#     a shell or without its role (env -u CEL_ROLE, unset, setsid, nohup,
#     `&`, bash -c), it is not core answering - the builders' own rule
#     below refuses them these verbs however wrapped;
#   - no pty wrapper (script, socat, expect, unbuffer, a python or perl pty)
#     on a line that answers or drops - a terminal is not a person;
#   - no agent posts to the dashboard's decisions API (/api/decide), which
#     answers as the owner's person;
#   - no agent sources lib/decide.sh or lib/decide_bridge.sh or calls a
#     _decide_* function: the internals (the bridge's in-process Focus Flow
#     answer among them) are cel's own, reached through `cel decide` only.
_GUARD_DECIDE_CORE_WRAPPED_DENY='deny core relays the owner'"'"'s word as itself: cel decide answer|drop|defer|return on a plain line, never detached, backgrounded, wrapped in a shell or without its role'
_GUARD_DECIDE_DASH_API_DENY='deny the dashboard'"'"'s decisions API (/api/decide) answers as the owner'"'"'s person - an agent does not answer or drop an owner question; withdraw your own with cel decide withdraw <id> --why <text>'
_GUARD_DECIDE_PTY_DENY='deny a terminal is not a person: no pty wrapper (script, socat, expect, unbuffer, a python or perl pty) around cel decide answer|drop|defer|return - an agent does not answer, drop or defer an owner question'
_GUARD_DECIDE_INTERNALS_DENY='deny cel decide'"'"'s internals (lib/decide.sh, lib/decide_bridge.sh, the _decide_* functions) are cel'"'"'s own - run cel decide; an agent never answers or drops an owner question'
_guard_decide_wrapped() { # <raw command> -> 0 when it sheds the role or detaches
  local r="$1"
  [[ "$r" =~ (^|[^[:alnum:]_-])(setsid|nohup|disown|unset|env)([^[:alnum:]_-]|$) ]] && return 0
  [[ "$r" =~ (^|[^[:alnum:]_-])(ba|z|da|k)?sh[[:space:]]+-[[:alpha:]]*c ]] && return 0
  [[ "$r" =~ (^|[^&\>\<|])\&($|[^&\>]) ]]
}
_guard_decide_pty() { # <raw command> -> 0 when a line that answers or drops runs under a pty wrapper
  local r="${1,,}"
  [[ "$r" =~ decide[\"\',[:space:]]{1,6}(answer|drop|defer|return)([^[:alnum:]_-]|$) ]] || return 1
  [[ "$r" =~ (^|[^[:alnum:]_-])(script|socat|expect|unbuffer|pexpect|ptyprocess|zpty|pty|openpty|forkpty|io::pty)([^[:alnum:]_-]|$) ]]
}
_guard_sends_request() { # <raw command> -> 0 when it sends an HTTP request
  [[ "$1" =~ (^|[^[:alnum:]_-])(curl|wget|https?|xh|nc|ncat|socat)([^[:alnum:]_-]|$) ]] \
    || [[ "$1" == *fetch\(* ]] || [[ "$1" == *urllib* ]] || [[ "$1" == *requests.* ]]
}
_guard_decide_dash_api() { # <raw command> -> 0 when it sends a request to the decisions API
  [[ "$1" == *api/decide* ]] && _guard_sends_request "$1"
}
_guard_decide_person_only() { # <role> <normalised command> <raw command> -> 0 and deny <reason> when refused
  [[ "$3" == *decide* ]] || return 1
  [ "$1" != other ] || [ -n "${CEL_ROLE:-}" ] || return 1
  if _guard_decide_dash_api "$3"; then printf '%s' "$_GUARD_DECIDE_DASH_API_DENY"; return 0; fi
  if _guard_decide_pty "$3"; then printf '%s' "$_GUARD_DECIDE_PTY_DENY"; return 0; fi
  if _guard_starts "$2" '_decide_[A-Za-z0-9_]+' '(\.|source)( [^ ]+)* [^ ]*decide(_bridge)?\.sh'; then
    printf '%s' "$_GUARD_DECIDE_INTERNALS_DENY"; return 0
  fi
  [ "$1" = core ] && _guard_decide_wrapped "$3" && _guard_starts "$2" 'cel decide (answer|drop|defer|return)' || return 1
  printf '%s' "$_GUARD_DECIDE_CORE_WRAPPED_DENY"
}

# A PRODUCT'S PIPELINE IS SAVED, AND A RUN STARTED FROM AN ASK, BY ITS
# OWNER (docs/pipelines.md "Saving", "Starting a run from an ask"). `cel
# pipeline save` writes the file and `cel pipeline run start` makes a run of
# it, and each refuses an agent itself, by its launch (cel-inbox
# agent_mailbox); the dashboard's Save and Start run are those commands, run
# by the owner's dashboard. This is the tripwire in front of them, for every
# agent role (a person's own shell, `other` with no CEL_ROLE, is untouched):
# a line that runs `cel pipeline save` without --check, or `cel pipeline run
# start`, however the segmenter reads it, and a request to the dashboard's
# doors for them (/api/v2/pipeline/save, /api/v2/pipeline/start), as no
# agent posts to /api/decide. Checking a draft (save --check, validate),
# reading runs (run list|show) and reading the code stay open.
_GUARD_PIPELINE_SAVE_DENY='deny saving a product'"'"'s pipeline is the owner'"'"'s, from his own shell or his dashboard, never an agent'"'"'s - check a draft with cel pipeline save <product> --file <path> --check, and tell the owner what to change'
_GUARD_PIPELINE_START_DENY='deny starting a run from an ask is the owner'"'"'s, from his own shell or his dashboard, never an agent'"'"'s - tell the owner what to ask for; cel pipeline run list|show read runs'
_guard_pipeline_run_start() { # <normalised segment> -> 0 when it runs `cel pipeline run start`
  [[ "$1" =~ ^cel\ pipeline\ run(\ |$) ]] || return 1
  # --request is start's alone, and its text may be any words once quotes go
  [[ " $1 " == *" --request"* ]] && return 0
  local -a w
  read -ra w <<<"${1#cel pipeline run}"
  local i=0
  while [ "$i" -lt "${#w[@]}" ]; do
    case "${w[i]}" in
      --latest) i=$((i + 2)) ;;
      -*) i=$((i + 1)) ;;
      *) [ "${w[i]}" = start ]; return ;;
    esac
  done
  return 1
}
_GUARD_PIPELINE_ACK_DENY='deny acknowledging a halted run'"'"'s record is the owner'"'"'s, from his own shell, never an agent'"'"'s - cel pipeline run show reads the run; tell the owner which run and from which seq'
_guard_pipeline_run_ack() { # <normalised segment> -> 0 when it runs `cel pipeline run acknowledge`
  [[ "$1" =~ ^cel\ pipeline\ run(\ |$) ]] || return 1
  # --from is acknowledge's alone
  [[ " $1 " == *" --from"* ]] && return 0
  local -a w
  read -ra w <<<"${1#cel pipeline run}"
  local i=0
  while [ "$i" -lt "${#w[@]}" ]; do
    case "${w[i]}" in
      --latest|--request|--note) i=$((i + 2)) ;;
      -*) i=$((i + 1)) ;;
      *) [ "${w[i]}" = acknowledge ]; return ;;
    esac
  done
  return 1
}
_guard_pipeline_owner() { # <role> <normalised command> <raw command> -> 0 and deny <reason> when refused
  [[ "$3" == *pipeline* ]] || return 1
  [ "$1" != other ] || [ -n "${CEL_ROLE:-}" ] || return 1
  if _guard_sends_request "$3"; then
    if [[ "$3" == *api/v2/pipeline/save* ]]; then printf '%s' "$_GUARD_PIPELINE_SAVE_DENY"; return 0; fi
    if [[ "$3" == *api/v2/pipeline/start* ]]; then printf '%s' "$_GUARD_PIPELINE_START_DENY"; return 0; fi
  fi
  local seg
  while IFS= read -r seg || [ -n "$seg" ]; do
    if [[ "$seg" =~ ^cel\ pipeline\ save(\ |$) ]] && [[ " $seg " != *" --check "* ]]; then
      printf '%s' "$_GUARD_PIPELINE_SAVE_DENY"; return 0
    fi
    if _guard_pipeline_run_start "$seg"; then printf '%s' "$_GUARD_PIPELINE_START_DENY"; return 0; fi
    if _guard_pipeline_run_ack "$seg"; then printf '%s' "$_GUARD_PIPELINE_ACK_DENY"; return 0; fi
  done < <(_guard_segments "$2")
  return 1
}

# SKILLS ARE THE OWNER'S TO CHANGE (docs/skills.md): `cel skills edit|rm|restore|
# scope|add|set-on|set-off|off|on` writes them, and each refuses an agent itself (lib/skills.sh
# _skills_person). This is the tripwire in front of them, for every agent role (a
# person's own shell is untouched): a line that runs one of those verbs, however the
# segmenter reads it, and a request to the dashboard's Skills doors for a write
# (/api/v2/skills/<write>). `cel skills add --check` (it writes nothing) and the reads
# (list, show, sets) stay open.
_GUARD_SKILLS_DENY='deny changing skills is the owner'"'"'s, from his own shell or his dashboard, never an agent'"'"'s - read them with cel skills list|show, and tell the owner what to change'
_guard_skills_owner() { # <role> <normalised command> <raw command> -> 0 and deny <reason> when refused
  [[ "$3" == *skills* ]] || return 1
  [ "$1" != other ] || [ -n "${CEL_ROLE:-}" ] || return 1
  if _guard_sends_request "$3" && [[ "$3" =~ api/v2/skills/(edit|rm|restore|scope|add|set-on|set-off|off|on)([^a-z-]|$) ]]; then
    printf '%s' "$_GUARD_SKILLS_DENY"; return 0
  fi
  local seg
  while IFS= read -r seg || [ -n "$seg" ]; do
    if [[ "$seg" =~ ^cel\ skills\ (edit|rm|restore|scope|add|set-on|set-off|off|on)(\ |$) ]] \
      && [[ " $seg " != *" --check "* ]]; then
      printf '%s' "$_GUARD_SKILLS_DENY"; return 0
    fi
  done < <(_guard_segments "$2")
  return 1
}

# THE SETTINGS SCREEN'S SAVE IS THE OWNER'S, AS SKILLS ARE (cel settings set,
# lib/settings.sh): no agent runs it, however it is wrapped, nor posts to the
# dashboard's write door (/api/v2/settings/save). `cel settings set --check`
# (it writes nothing), `list` and `unused` stay open.
_GUARD_SETTINGS_DENY='deny changing settings is the owner'"'"'s, from his own shell or his dashboard, never an agent'"'"'s - read them with cel settings list, check a value with cel settings set <key> <value> --check, and tell the owner what to change'
_guard_settings_owner() { # <role> <normalised command> <raw command> -> 0 and deny <reason> when refused
  [[ "$3" == *settings* ]] || return 1
  [ "$1" != other ] || [ -n "${CEL_ROLE:-}" ] || return 1
  if _guard_sends_request "$3" && [[ "$3" =~ api/v2/settings/save([^a-z-]|$) ]]; then
    printf '%s' "$_GUARD_SETTINGS_DENY"; return 0
  fi
  local seg
  while IFS= read -r seg || [ -n "$seg" ]; do
    if [[ "$seg" =~ ^cel\ settings\ set(\ |$) ]] && [[ " $seg " != *" --check "* ]]; then
      printf '%s' "$_GUARD_SETTINGS_DENY"; return 0
    fi
  done < <(_guard_segments "$2")
  return 1
}

# SAVING SUBAGENT MODELS IS THE OWNER'S, AS SETTINGS ARE (cel subagents set,
# lib/subagents.sh): no agent runs it, however it is wrapped, nor posts to the
# dashboard's write door (/api/v2/subagents/save). `set --check`, `list`,
# `check` and `spend` stay open.
_GUARD_SUBAGENTS_DENY='deny changing subagent models is the owner'"'"'s, from his own shell or his dashboard, never an agent'"'"'s - read them with cel subagents list, check a value with cel subagents set <class> <model> --check, and tell the owner what to change'
_guard_subagents_owner() { # <role> <normalised command> <raw command> -> 0 and deny <reason> when refused
  [[ "$3" == *subagents* ]] || return 1
  [ "$1" != other ] || [ -n "${CEL_ROLE:-}" ] || return 1
  if _guard_sends_request "$3" && [[ "$3" =~ api/v2/subagents/save([^a-z-]|$) ]]; then
    printf '%s' "$_GUARD_SUBAGENTS_DENY"; return 0
  fi
  local seg
  while IFS= read -r seg || [ -n "$seg" ]; do
    if [[ "$seg" =~ ^cel\ subagents\ (set|unset)(\ |$) ]] && [[ " $seg " != *" --check "* ]]; then
      printf '%s' "$_GUARD_SUBAGENTS_DENY"; return 0
    fi
  done < <(_guard_segments "$2")
  return 1
}

# THE ACCOUNTS SCREEN'S SAVE AND APPLY ARE THE OWNER'S, AS THE PIPELINE'S ARE
# (tools/dash/app Accounts): the dashboard's doors for them are refused to
# every agent. The dashboard server runs outside any agent's process, so cel's
# own agent test cannot see an agent that posts to it: this is the tripwire.
# Reading the screen's feed and reading the code stay open.
_GUARD_ACCOUNTS_DENY='deny saving or applying the gateway pools is the owner'"'"'s, from his own shell or his dashboard, never an agent'"'"'s - tell the owner what to change'
_GUARD_ACCOUNT_SWITCH_DENY='deny switching a gateway account on or off is the owner'"'"'s, from his own shell or his dashboard, never an agent'"'"'s - tell the owner what to change'
_guard_accounts_owner() { # <role> <normalised command> <raw command> -> 0 and deny <reason> when refused
  [[ "$3" == *api/v2/accounts/* ]] || return 1
  [ "$1" != other ] || [ -n "${CEL_ROLE:-}" ] || return 1
  if _guard_sends_request "$3" && { [[ "$3" == *api/v2/accounts/save* ]] || [[ "$3" == *api/v2/accounts/apply* ]]; }; then
    printf '%s' "$_GUARD_ACCOUNTS_DENY"; return 0
  fi
  if _guard_sends_request "$3" && [[ "$3" == *api/v2/accounts/switch* ]]; then
    printf '%s' "$_GUARD_ACCOUNT_SWITCH_DENY"; return 0
  fi
  return 1
}

# A SHARED AGENT IS STOPPED AND STARTED BY THE OWNER (docs/shared-agents.md
# "Stop and start"). `cel shared stop` ends every product's running job of
# it and `cel shared start` lets it take jobs again; each refuses an agent
# itself, by its launch (cel-inbox agent_mailbox). This is the tripwire in
# front of them, for every agent role (a person's own shell, `other` with
# no CEL_ROLE, is untouched): a line that runs either, however the
# segmenter reads it. `cel shared list`, `validate` and reading the code
# stay open.
_GUARD_SHARED_STOP_DENY='deny stopping or starting a shared agent is the owner'"'"'s, from his own shell, never an agent'"'"'s - cel shared list says what each is doing; tell the owner what you would stop or start, and why'
_guard_shared_owner() { # <role> <normalised command> <raw command> -> 0 and deny <reason> when refused
  [[ "$3" == *shared* ]] || return 1
  [ "$1" != other ] || [ -n "${CEL_ROLE:-}" ] || return 1
  local seg
  while IFS= read -r seg || [ -n "$seg" ]; do
    if [[ "$seg" =~ ^cel\ shared\ (stop|start)(\ |$) ]]; then printf '%s' "$_GUARD_SHARED_STOP_DENY"; return 0; fi
  done < <(_guard_segments "$2")
  return 1
}

# THE BOTS ARE THE OWNER'S, AS SHARED AGENTS ARE (cel bot enable|disable|run|add|set-workspace, lib/bot.sh): no agent runs one,
# however it is wrapped, nor posts to the dashboard's bot write doors (/api/v2/bots/enable|disable|run|add|set-workspace). The
# verb refuses an agent by its launch; this is the tripwire in front of it for the shell and the dashboard's doors. `cel bot list`,
# `validate`, `templates` and `guard` stay open, and so does reading the code.
_GUARD_BOTS_DENY='deny changing bots is the owner'"'"'s, from his own shell or his dashboard, never an agent'"'"'s - read them with cel bot list, check one with cel bot validate, and tell the owner what to change'
_guard_bots_owner() { # <role> <normalised command> <raw command> -> 0 and deny <reason> when refused
  [[ "$3" == *bot* ]] || return 1
  [ "$1" != other ] || [ -n "${CEL_ROLE:-}" ] || return 1
  if _guard_sends_request "$3" && [[ "$3" =~ api/v2/bots/(enable|disable|run|add|set-workspace)([^a-z-]|$) ]]; then
    printf '%s' "$_GUARD_BOTS_DENY"; return 0
  fi
  local seg
  while IFS= read -r seg || [ -n "$seg" ]; do
    if [[ "$seg" =~ ^cel\ bot\ (enable|disable|run|add|set-workspace)(\ |$) ]]; then
      printf '%s' "$_GUARD_BOTS_DENY"; return 0
    fi
  done < <(_guard_segments "$2")
  return 1
}

# AN AGENT READS ITS OWN MAIL. `cel inbox read --for <someone else>` moves
# their cursor, so their mail is gone before they see it; watch prints it,
# wait holds their one waiter's lock, count reports their backlog. The
# command refuses it to an agent by its launch (cel-inbox ident.rs
# `for_refused`); this is the tripwire in front of it, for every agent role
# (core included: root, the one mailbox it reads, is its own; a person's own
# shell, `other` with no CEL_ROLE, is untouched), on a command that runs one
# of those four verbs with a --for that is not its own mailbox -
# CEL_INBOX_ME as its launch set it, root for core - however it is wrapped:
# the segmenter reads through a path to bin/cel, cel's global flags, bash -c,
# env, setsid and nohup, and a program's own argument list (`["cel",
# "inbox", "read", ...]`) is read too. Its own may be spelled any way
# cel_alias_norm folds, or as "$CEL_INBOX_ME"; any other expansion, or a
# --for with nothing after it, is refused, since the guard cannot read it.
# A message that only quotes such a line is data, not a run of it. The one
# exception is cel-inbox's too (ident.rs count_refused): a plain count - never
# --json, whose items carry the messages - of a reviewer's mailbox by the
# agent that owns its pull request, the count retiring it asks
# (lib/reviewer-retirement.sh reviewer_count_owner decides, for both, by the
# workspace the agent's launch named - CEL_WORKSPACE - never the receipt's).
_guard_alias_norm() { # <name> -> _GAN, cel_alias_norm's alias (lib/common.sh), by builtins
  local n="${1,,}"
  n="${n//[^a-z0-9_-]/-}"
  while [[ "$n" == *--* ]]; do n="${n//--/-}"; done
  n="${n#"${n%%[a-z]*}"}"
  if [ "${#n}" -gt 32 ]; then n="${n:0:32}"; else while [ "${#n}" -lt 32 ] && [ "${n%-}" != "$n" ]; do n="${n%-}"; done; fi
  _GAN="$n"
}
_guard_inbox_own() { # <--for value> <own mailbox> -> 0 when it names that mailbox
  [ -n "$1" ] && [ -n "$2" ] || return 1
  case "$1" in '$CEL_INBOX_ME'|'${CEL_INBOX_ME}') return 0 ;; *[\$\`\\*?]*) return 1 ;; esac
  _guard_alias_norm "$1"; [ "$_GAN" = "$2" ]
}
_guard_inbox_count_owner() { # <--for value> <own mailbox> <the count's words...> -> 0 when the exception holds
  local v="$1" own="$2" w lib="${BASH_SOURCE[0]%/*}"; shift 2
  [ -n "$own" ] && [[ "$v" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || return 1
  for w in "$@"; do [[ "$w" != --json* ]] || return 1; done
  _guard_alias_norm "$v"
  ( . "$lib/workspace.sh" && . "$lib/rex.sh" && . "$lib/reviewer-retirement.sh" \
      && reviewer_count_owner "$_GAN" "$own" "${CEL_WORKSPACE:-}" ) 2>/dev/null
}
# `cel store import|export|switch|back|reconcile` move mail between the files and the store, `copy|restore` between the
# store and its copy: core and the owner run them (the steward too, and it has no guard).
# The store is cel's own file beside the mailboxes; an agent that moves them would decide what the next runtime reads.
_GUARD_STORE_MOVE_DENY='deny cel store import, export, switch, back, reconcile, copy and restore move mail between the files, the store and its copy - core and the owner run them; an agent does not. Ask core: cel inbox send root "<what you need>"'
_guard_store_move() { # <command> -> 0 when one command it runs is a cel store verb that moves mail
  # The commands are read normalised (_guard_segments: quotes and a path to cel gone, each command on its own line),
  # so `cel store "switch"`, `/bin/cel store switch` and `bash -c 'cel store back'` are all the same command.
  local piece segs
  segs="$(_guard_segments "$1")"
  while IFS= read -r piece || [ -n "$piece" ]; do
    [[ "$piece" =~ ^cel[[:space:]]+store[[:space:]]+(import|export|switch|back|reconcile|copy|restore)([[:space:]]|$) ]] && return 0
  done <<< "$segs"
  return 1
}

_guard_inbox_for() { # <role> <commands> -> 0 and deny <reason> when refused
  [[ "$2" == *inbox* && "$2" == *--for* ]] || return 1
  [ "$1" != other ] || [ -n "${CEL_ROLE:-}" ] || return 1
  local own="${CEL_INBOX_ME:-}" seg flat i v verb
  local -a w
  local re=' cel +inbox +(read|count|wait|watch|open|resolve) (.*)$' strip='[],[()]' mine='its own (no CEL_INBOX_ME names it)'
  if [ -z "$own" ] && { [ "$1" = core ] || [ "${CEL_ROLE:-}" = core ]; }; then own=root; fi
  _guard_alias_norm "$own"; own="$_GAN"
  while IFS= read -r seg || [ -n "$seg" ]; do
    [[ "$seg" == *--for* ]] || continue
    # `cel inbox <verb>` as the command, or as a program's argument list
    [[ "$seg" =~ ^cel\ inbox\  || "$seg" == *,* ]] || continue
    flat=" ${seg//$strip/ } "
    [[ "$flat" =~ $re ]] || continue
    read -r -a w <<< "${BASH_REMATCH[2]}"; verb="${BASH_REMATCH[1]}"
    for i in "${!w[@]}"; do
      case "${w[i]}" in
        --for) v="${w[i + 1]-}" ;;
        --for=*) v="${w[i]#--for=}" ;;
        *) continue ;;
      esac
      _guard_inbox_own "$v" "$own" && continue
      if [ "$verb" = count ] && _guard_inbox_count_owner "$v" "$own" "${w[@]}"; then continue; fi
      printf 'deny an agent reads only its own mailbox: cel inbox read|count|wait|watch|open|resolve --for %s is not %s - reading it moves its cursor, so its mail is gone before it sees it. Drop --for, and reach %s with cel inbox send %s "<what you need>"' \
        "${v:-<unreadable>}" "${own:-$mine}" "${v:-them}" "${v:-<who>}"
      return 0
    done
  done < <(_guard_segments "$2")
  return 1
}

# A FORCED REX UPGRADE IS THE OWNER'S ORDER (lib/rex.sh rex_upgrade_round):
# it ends every agent's turn and every live review. The command refuses an
# agent by its launch (cel_agent_marked); this is the tripwire in front of
# it, for every agent role (a person's own shell, `other` with no CEL_ROLE,
# is untouched): a line that runs cel with `rex-upgrade` and `--force`
# anywhere in it - `cel agent rex-upgrade --force`, the old `cel sessions`
# spelling, behind env, bash -c, setsid or xargs, or as a program's argument
# list - and any line that sets or exports the round's own switch,
# CEL_REX_UPGRADE_FORCE, with or without cel on it. A message that only
# quotes such a line is data, not a run of it.
_GUARD_REX_FORCE_DENY='deny forcing a Rex upgrade is the owner'"'"'s order, from the owner'"'"'s own terminal: an agent runs neither cel agent rex-upgrade --force nor anything that sets CEL_REX_UPGRADE_FORCE - cel agent rex-upgrade --check says what is in the way; ask the owner'
_guard_rex_upgrade_force() { # <role> <commands> -> 0 when refused
  [[ "$2" == *CEL_REX_UPGRADE_FORCE* || "$2" == *rex-upgrade* ]] || return 1
  [ "$1" != other ] || [ -n "${CEL_ROLE:-}" ] || return 1
  local flat=" ${2//[\"\'\[\],]/ } " re
  re='(^|[^A-Za-z0-9_])CEL_REX_UPGRADE_FORCE[[:space:]]*='
  [[ "$flat" =~ $re ]] && return 0
  re='(^|[[:space:];&|(])(export|declare|typeset|readonly|local|env)[[:space:]][^;&|]*CEL_REX_UPGRADE_FORCE'
  [[ "$flat" =~ $re ]] && return 0
  re='(^|[^A-Za-z0-9_.-])(cel|[^[:space:]]*/cel)[[:space:]]'
  [[ "$flat" =~ $re ]] || return 1
  re='[^A-Za-z0-9_-]rex-upgrade[^A-Za-z0-9_-]'
  [[ "$flat" =~ $re ]] || return 1
  re='[^A-Za-z0-9_-]--force[^A-Za-z0-9_-]'
  [[ "$flat" =~ $re ]]
}

# A PRODUCT'S BACKLOG CHANGES THROUGH `cel backlog` ONLY (lib/backlog.sh): its
# verbs check who is asking, so a builder cannot rewrite the acceptance
# criteria it is judged by, and no write skips the lock. The file backend's
# store - <ws>/.cel/products/<p>/backlog.yaml with its lock, log and cache -
# is refused to every agent's edit tools, and to a shell command that writes
# there: a redirect into it, or a file-changing command (sed -i, tee, rm, mv,
# cp, ...) that names it, its product folder, or a glob reaching it. Reading
# stays open to everyone (cel backlog list|show is the way). Best-effort,
# like every same-user rule here.
_guard_backlog_path() { # <absolute path> -> 0 when it is a backlog store file
  [[ "$1" =~ /\.cel/products/[^/]+/backlog\.[^/]*$ ]]
}
_GUARD_BACKLOG_DENY='deny a product'"'"'s backlog (<ws>/.cel/products/<p>/backlog.*) changes only through cel backlog, whose verbs check who is asking - read it with cel backlog list|show'
_guard_backlog_target() { # <word> <dirs, tab-separated> -> 0 when the word reaches a store file
  local w="$1" d head last
  local -a ds
  IFS=$'\t' read -r -a ds <<< "$2"
  [[ "$w" =~ \.cel/products/[^/[:space:]]+/backlog\. ]] && return 0
  for d in "${ds[@]}"; do
    if [[ "$w" == *[\*\?\[]* ]]; then
      # a glob: its folder resolved, its last component matched against every store
      # file's name (the working file, its archive, lock, log and cache)
      head="${w%/*}" last="${w##*/}"
      [[ "$w" == */* ]] || head=.
      [[ "$head" != *[\*\?\[\$\`]* ]] || continue
      _guard_norm "$d" "$head" || continue
      [[ "$_GN" =~ /\.cel/products/[^/]+$ ]] || continue
      local f
      for f in backlog.yaml backlog.archive.yaml backlog.lock backlog.log.jsonl backlog.cache.json; do
        # shellcheck disable=SC2053 # the component is a pattern on purpose
        [[ $f == $last ]] && return 0
      done
      continue
    fi
    _guard_norm "$d" "$w" || continue
    _guard_backlog_path "$_GN" && return 0
    [[ "$_GN" =~ /\.cel/products(/[^/]+)?$ ]] && return 0
    _guard_backlog_path "$(_guard_resolve "$_GN")" && return 0
  done
  return 1
}
_guard_backlog_write() { # <command> -> 0 when a piece writes to a backlog store
  [[ "$1" == *backlog* || "$1" == *products* || "$1" == *'*'* || "$1" == *'?'* ]] || return 1
  _guard_shell_writes_to _guard_backlog_target "$1"
}

# A SHELL WRITE THAT REACHES <target>: a redirect into it, or a file-changing
# command (tee, rm, mv, cp, touch, truncate, install, rsync, ln, chmod,
# chown, dd, unlink, shred; sed, perl and yq with -i) with a word that does.
# <target> is a function of a word and the tab-separated directories its
# command may run in. Interpreters (python3 -c, node -e) and a path built
# from a variable are not seen: best-effort, like every same-user rule here.
_guard_shell_writes_to() { # <target-fn> <command> -> 0 when a piece does
  local target="$1" i seg w k writer
  local -a t
  local -; set -f
  _guard_walk "$2"
  for i in "${!_GW_SEG[@]}"; do
    seg="${_GW_SEG[i]}"
    # shellcheck disable=SC2206 # word splitting is the point; globbing is off
    t=($seg)
    [ "${#t[@]}" -gt 0 ] || continue
    writer=0
    case "${t[0]##*/}" in
      tee|rm|mv|cp|touch|truncate|install|rsync|ln|chmod|chown|dd|unlink|shred) writer=1 ;;
      sed|perl|yq) [[ " $seg " =~ \ -[A-Za-z]*i ]] && writer=1 ;;
    esac
    for k in "${!t[@]}"; do
      w="${t[k]}"
      case "$w" in
        *'>'*) w="${w##*>}"; [ -n "$w" ] || w="${t[k + 1]:-}" ;;
        *) [ "$writer" = 1 ] && [ "$k" -gt 0 ] || continue; w="${w#*=}" ;;
      esac
      [ -n "$w" ] && [[ "$w" != -* ]] || continue
      "$target" "$w" "${_GW_DIRS[i]}" && return 0
    done
  done
  return 1
}

# WHO MAY RUN A BACKLOG WRITE, BY VERB. `cel backlog` treats a process with
# no agent role as a person (the owner, or the people: member its login's
# me: names), so an agent that sheds its role and its ancestry (env -u
# CEL_ROLE setsid -f ..., nohup, bash -c) would pass as one. The guard sees
# the command whatever wraps it, so it refuses by verb: the seat's verbs to
# every agent but a product lead (CEL_ROLE=lead), the builder's to every
# role but the product's solo agent and its lanes. The verbs still check the
# product and the launch themselves; this only stops the person path.
_GUARD_BACKLOG_SEAT_VERBS='add|edit|rank|assign|drop|ready|accept|reject|archive|restore'
_GUARD_BACKLOG_BUILDER_VERBS='take|link|built|release'
_guard_backlog_verb() { # <role> <commands> -> deny <reason>, or nothing
  if [ "${CEL_ROLE:-}" != lead ] && _guard_starts "$2" "cel backlog ($_GUARD_BACKLOG_SEAT_VERBS)"; then
    printf 'deny cel backlog %s are the product lead seat'"'"'s (its lead agent, or a person in their own shell) - ask <product>-lead, or the owner by cel decide ask' "${_GUARD_BACKLOG_SEAT_VERBS//|/, }"
    return 0
  fi
  case "$1" in solo|orchestrator) [ "${CEL_ROLE:-}" != lead ] && return 0 ;; esac
  if _guard_starts "$2" "cel backlog ($_GUARD_BACKLOG_BUILDER_VERBS)"; then
    printf 'deny cel backlog %s are the product builder'"'"'s (<product>-orch or one of its lanes) - ask it by cel inbox send <product>-orch' "${_GUARD_BACKLOG_BUILDER_VERBS//|/, }"
  fi
}

# WHICH PERSON A LOGIN IS lives in <ws>/workspace.local.yaml (me:, lib/
# workspace.sh ws_me), and `cel backlog` and `cel decide` trust it for a
# process with no agent role. No agent writes that file - by edit tool or by
# shell (_guard_shell_writes_to) - so none can name itself a person who holds
# a seat. Reading it stays open. Best-effort, like every same-user rule here.
_guard_ws_local_path() { # <absolute path> -> 0 when it is a workspace.local.yaml
  [[ "${1##*/}" == workspace.local.yaml ]]
}
_GUARD_WS_LOCAL_DENY='deny workspace.local.yaml (this login'"'"'s me: and per-box overrides) is the person'"'"'s own file - no agent writes it; ask the owner'
_guard_ws_local_target() { # <word> <dirs, tab-separated> -> 0 when the word reaches one
  local w="$1" d head last
  local -a ds
  _guard_ws_local_path "$w" && return 0
  IFS=$'\t' read -r -a ds <<< "$2"
  for d in "${ds[@]}"; do
    if [[ "$w" == *[\*\?\[]* ]]; then
      # a glob in a workspace folder whose last component matches the file
      head="${w%/*}" last="${w##*/}"
      [[ "$w" == */* ]] || head=.
      [[ "$head" != *[\*\?\[\$\`]* ]] || continue
      _guard_norm "$d" "$head" || continue
      # shellcheck disable=SC2053 # the component is a pattern on purpose
      [ -f "$_GN/workspace.yaml" ] && [[ workspace.local.yaml == $last ]] && return 0
      continue
    fi
    _guard_norm "$d" "$w" || continue
    _guard_ws_local_path "$(_guard_resolve "$_GN")" && return 0
  done
  return 1
}
_guard_ws_local_write() { # <command> -> 0 when a piece writes a workspace.local.yaml
  [[ "$1" == *workspace* || "$1" == *'*'* || "$1" == *'?'* || "$1" == *'['* ]] || return 1
  _guard_shell_writes_to _guard_ws_local_target "$1"
}

# A WORKSPACE'S OWN FOLDER UNDER .cel/: <ws>/.cel/<folder>/, where <ws> holds
# a workspace.yaml - never a product repo's own .cel/<folder>/.
_guard_ws_cel_path() { # <folder> <absolute path> -> 0 when it is that folder or in it
  [[ "$2" =~ ^(.*)/\.cel/$1(/.*)?$ ]] && [ -f "${BASH_REMATCH[1]}/workspace.yaml" ]
}
_guard_ws_cel_target() { # <folder> <word> <dirs, tab-separated> -> 0 when the word reaches it
  local f="$1" w="$2" d head last
  local -a ds
  IFS=$'\t' read -r -a ds <<< "$3"
  for d in "${ds[@]}"; do
    if [[ "$w" == *[\*\?\[]* ]]; then
      # a glob: its folder resolved, its last component matched against the folder's
      head="${w%/*}" last="${w##*/}"
      [[ "$w" == */* ]] || head=.
      [[ "$head" != *[\*\?\[\$\`]* ]] || continue
      _guard_norm "$d" "$head" || continue
      _guard_ws_cel_path "$f" "$_GN" && return 0
      # shellcheck disable=SC2053 # the component is a pattern on purpose
      [[ "$_GN" =~ /\.cel$ ]] && [ -f "${_GN%/.cel}/workspace.yaml" ] && [[ $f == $last ]] && return 0
      continue
    fi
    _guard_norm "$d" "$w" || continue
    _guard_ws_cel_path "$f" "$_GN" && return 0
    _guard_ws_cel_path "$f" "$(_guard_resolve "$_GN")" && return 0
  done
  return 1
}

# THE RISK CHECKPOINT'S RECORD IS WRITTEN BY ITS OWN WRITERS ONLY (lib/
# checkpoint.sh): `cel pr land`'s record step, `cel checkpoint record`, `cel
# checkpoint replay` and the steward's labelling step (outcomes, cards, the
# owner's labels and replays).
# <ws>/.cel/checkpoint/ - the calls the checkpoint learns from, append-only
# and keyed by head - is refused to every agent's edit tools and to a shell
# command that writes there (a redirect into it, or a file-changing command
# naming it, the folder, or a glob reaching it), so no agent can rewrite the
# call its own PR got. Reading stays open to everyone (cel checkpoint show|
# list is the way). Only the WORKSPACE's folder: a product repo's own
# .cel/checkpoint/ (its rules, judged from the base branch) is a repo file
# like any other. Best-effort, like every same-user rule here.
_guard_checkpoint_path() { _guard_ws_cel_path checkpoint "$1"; }
_GUARD_CHECKPOINT_DENY='deny the risk checkpoint'"'"'s calls and labels (<ws>/.cel/checkpoint/) are written only by cel pr land, cel checkpoint record|replay and the steward'"'"'s labelling step - read them with cel checkpoint show|list|labels|gate'
_guard_checkpoint_target() { _guard_ws_cel_target checkpoint "$@"; }
_guard_checkpoint_write() { # <command> -> 0 when a piece writes to the record folder
  [[ "$1" == *checkpoint* || "$1" == *'*'* || "$1" == *'?'* || "$1" == *'['* ]] || return 1
  _guard_shell_writes_to _guard_checkpoint_target "$1"
}

# THE QA RECORDING'S STATUS IS HOST STATE (lib/checkpoint.sh _qa_status_file): ${XDG_STATE_HOME:-~/.local/state}/cel/qa-record/
# holds one status per PR head, which the risk checkpoint reads as the ui-no-qa answer. Only the recorder writes it: an
# agent that could write it could lift that floor on its own UI PR. A shell command naming the folder is refused whole, as
# the sandbox's is - by its literal name, by a word that resolves into it, or through a variable the line sets (the line is
# read again with its values spelt out, _guard_cmd_reaches_qa_state) - and an edit tool may not write under it. The visuals
# stay in the PR's shots folder.
_guard_qa_state_dir() { printf ${1:+-v "$1"} '%s/cel/qa-record' "${XDG_STATE_HOME:-$HOME/.local/state}"; }
_guard_names_qa_state() { [[ "$1" =~ (^|/)cel/qa-record([^A-Za-z0-9_.-]|$) ]]; }
_guard_qa_state_path() { # <absolute path> -> 0 when it is the QA status folder or in it
  local d; _guard_qa_state_dir d
  [ "$1" = "$d" ] || [[ "$1" == "$d"/* ]]
}
# The QA status folder, as the line's commands read it: its name, its words resolved against the directory the line runs in,
# and its glob. _guard_folder judges the line as written, then spelt out, then with each substitution's path.
_guard_cmd_reaches_qa_state() { # <command> -> 0 when it does
  _guard_names_qa_state "$1" && return 0
  _guard_cmd_reaches _guard_qa_state_path "$1" && return 0
  _guard_glob_reaches "$(_guard_qa_state_dir)" "$1"
}
_GUARD_QA_STATE_DENY='deny the QA recording'"'"'s status (~/.local/state/cel/qa-record/) is written by the recorder alone - it answers the risk checkpoint'"'"'s ui-no-qa floor; read the outcome with cel checkpoint show, and record a head with cel qa record <repo>#<n>'

# A PRODUCT'S PIPELINE IS THE OWNER'S (docs/pipelines.md). <ws>/.cel/pipelines/
# holds the rules a product's changes are moved and judged by, so no agent
# edits the file that judges its own work: every role's edit tools and a
# shell command that writes there are refused, as for the checkpoint's
# record. Reading it and `cel pipeline validate` stay open to everyone; the
# owner edits it himself. Only the WORKSPACE's folder.
_guard_pipelines_path() { _guard_ws_cel_path pipelines "$1"; }
_GUARD_PIPELINES_DENY='deny a product'"'"'s pipeline (<ws>/.cel/pipelines/) is the owner'"'"'s to edit, by hand - read it, and check it with cel pipeline validate'
_guard_pipelines_target() { _guard_ws_cel_target pipelines "$@"; }
_guard_pipelines_write() { # <command> -> 0 when a piece writes to the pipelines folder
  [[ "$1" == *pipelines* || "$1" == *'*'* || "$1" == *'?'* || "$1" == *'['* ]] || return 1
  _guard_shell_writes_to _guard_pipelines_target "$1"
}

# A RUN'S RECORD IS WRITTEN ONLY THROUGH CEL (docs/pipelines.md "Runs").
# <ws>/.cel/runs/<product>/<id>/events.jsonl is a run's append-only log: its
# steps, the fields each handed over, verdicts, costs and moves, from which
# the run's state is derived. cel's own code appends to it (rust/crates/
# cel-pipeline: one lock per run, every event checked against the run
# first), so an agent's part reaches it only through a cel command; no agent
# rewrites the record of its own work by hand. Every role's edit tools and a
# shell command that writes there are refused, as for the checkpoint's
# record; reading stays open to everyone (cel pipeline run show|list is the
# way). Only the WORKSPACE's folder.
_guard_runs_path() { _guard_ws_cel_path runs "$1"; }

# The guard catches familiar writers and inline interpreters naming Rex's
# evidence. It does not sandbox code or protect a move of the parent.
_GUARD_RETIRE_DENY='deny only cel may write retirement evidence and its index (cel/rex/retirements/)'
_guard_retire_path() {
  local root="${XDG_STATE_HOME:-$HOME/.local/state}/cel/rex/retirements" custom="${CEL_REX_STATE:-}/retirements"
  [[ "$1/" == "$root/"* || ( -n "${CEL_REX_STATE:-}" && "$1/" == "$custom/"* ) ]]
}
_guard_retire_target() { # <word> <possible working directories>
  local d w="$1"
  local -a dirs
  case "$w" in
    '$CEL_REX_STATE'/retirements*|'${CEL_REX_STATE}'/retirements*|\
    '$XDG_STATE_HOME'/cel/rex/retirements*|'${XDG_STATE_HOME}'/cel/rex/retirements*) return 0 ;;
  esac
  IFS=$'\t' read -r -a dirs <<< "$2"
  for d in "${dirs[@]}"; do
    if [[ "$w" == *[*?[]* || "$w" == *$'\005'* ]]; then
      # Check both a glob inside the folder and one matching the folder itself.
      # Keep the glob walk local: the enclosing writer walk may have more commands.
      local _GUARD_CWD="$d" head
      local -a _GW_DIRS _GW_SEG
      _guard_glob_prefix "$w"; head="${_GGP%/*}"
      if [[ "$_GGP" == */* ]] && _guard_norm "$d" "${head:-/}"; then
        _guard_retire_path "$_GN" && return 0
      fi
      _guard_glob_reaches "${XDG_STATE_HOME:-$HOME/.local/state}/cel/rex/retirements" "$w" && return 0
      [ -z "${CEL_REX_STATE:-}" ] || ! _guard_glob_reaches "$CEL_REX_STATE/retirements" "$w" || return 0
      continue
    fi
    _guard_norm "$d" "$w" || continue
    _guard_retire_path "$_GN" && return 0
    _guard_retire_path "$(_guard_resolve "$_GN")" && return 0
  done
  return 1
}
_guard_retire_write() {
  # Inline code can write without a shell redirect. As with QA status, judge
  # the path it names rather than trying to parse a second language.
  local interpreter='(^|[[:space:]/;|&])(node(js)?|python[0-9.]*|ruby|perl|bun|deno|php)([[:space:]]+[^[:space:];|&]+)*[[:space:]]+(-[A-Za-z]*[ec]|--eval)([[:space:]=]|$)'
  if [[ "$1" == *retirements* && "$1" =~ $interpreter ]]; then
    [[ "$1" =~ (^|/)cel/rex/retirements([^A-Za-z0-9_.-]|$) || "$1" == *'CEL_REX_STATE'*'/retirements'* ]] && return 0
    [[ -n "${CEL_REX_STATE:-}" && "$1" == *"$CEL_REX_STATE/retirements"* ]] && return 0
    _guard_cmd_reaches _guard_retire_path "$1" && return 0
  fi
  _guard_shell_writes_to _guard_retire_target "$1"
}
# A READ-ONLY REPO IS WRITTEN BY NO AGENT (workspace.yaml repos[].read_only, lib/workspace.sh): a client repo the workspace
# only reads. A write reaches one by its checkout - the directory it runs in, its own or a worktree's, or one a cd before it
# named, git -C / --git-dir / --work-tree moving it - or by a word naming the repo: its owner/name in a URL or remote, gh's
# --repo or -R, or a repos/owner/name API path. A variable the line sets stands for its value, and GH_REPO, set on the line
# (quoted or not), names the repo for a gh write. A command's output whose text names the repo (owner/name, a URL, or the
# name as a path's last part) refuses the line. A find's -exec command is a write in the directories find runs in; -execdir
# runs it in a directory that cannot be told. The repos are those of the agent's own workspace (CEL_WORKSPACE) and of the
# workspace that holds the checkout. The writes read are git push, gh's write verbs and gh api writes, tea's writes and curl's
# forge writes; reads (gh pr view, git fetch, tea pr list) stay open. While a workspace has such a repo, a write from a
# directory that cannot be told is refused too: the guard cannot rule it out. Every agent role is refused.
_GUARD_READ_ONLY_DENY='deny %s is read_only in workspace.yaml - this workspace only reads it, so no agent writes to it (no push, PR, comment, review, merge, close, release or forge API write)'
# Why a push's repo cannot be told, and what works instead (the reason rides in the unknown mark, ?<reason>, _guard_ro_scan_now)
_GUARD_RO_ENV_WHY='the guard cannot tell which repo this push goes to: the line sets %s, which can change the repository git pushes from, the config it reads its remotes and aliases from, or how it reaches them, so the push could go anywhere, and this workspace has a repo it only reads - nothing ran. Run the push in a call of its own, without setting %s on that line. The variables that count are HOME, XDG_CONFIG_HOME and every GIT_* variable, however the line sets them (an assignment, export, read, for, printf -v, ...)'
_GUARD_RO_ROUTE_WHY='the guard cannot tell which repo this push goes to: a command before it on the line %s, a change to where the push goes that the guard does not follow, and this workspace has a repo it only reads - nothing ran. Run the change and the push as two calls: the guard then reads the remote as git will'
# A push refused by name on a line that also changes where pushes go: a change the guard follows only adds to where the push may
# go (it cannot tell whether the change runs), so the checkout's own url still counts; one it does not follow leaves only the
# checkout's url. Two calls work only for a change to the push's own checkout (its config): one that points pushes away only in
# another checkout leaves this push where it was
_GUARD_RO_REPOINT_NOTE='; a command before it on the line changes where pushes go, and the guard judges the push by its checkout'"'"'s config as it is as well as with that change, since it cannot tell whether the change runs - if the change points the push away from %s, run the change and the push as two calls'
_GUARD_RO_ELSEWHERE_NOTE='; a command before it on the line points pushes away from %s, but in another checkout, not the one this push runs in, so this push reaches %s whatever that change does - it is refused, and would be refused as two calls too'
_GUARD_RO_ROUTE_NOTE='; a command before it on the line %s, which the guard does not follow, so the push is judged by the url its checkout has now - if that change points it away from %s, run the change and the push as two calls'
_GUARD_RO_NEW_WHY='the guard cannot tell which repo this push goes to: it runs in %s, a checkout the line makes or moves (git worktree add, git clone, cp, mv) or one that does not exist yet, so the guard cannot read its remotes, and this workspace has a repo it only reads - nothing ran. Push from that checkout in a call of its own'
# gh's read verbs. A gh write is judged by its verb, not by a list of write verbs: a verb that is not a read is a write, so a verb
# nobody listed is refused too (fail closed). gh's global flags (-R, --repo, --hostname) may come before the noun
_GUARD_GH_READ_VERBS=' view list status diff checks search clone checkout download watch logs log browse ls show get '
_guard_ro_gh_write() { # <command> -> 0 when the noun and verb of a gh command (its flags skipped) are a write
  local -a t
  local i w noun="" verb="" skip=0
  read -r -a t <<< "$1"
  for ((i = 1; i < ${#t[@]}; i++)); do
    w="${t[i]}"
    if [ "$skip" = 1 ]; then skip=0; continue; fi
    case "$w" in
      -R|--repo|--hostname) skip=1 ;;
      -*) ;;
      *) if [ -z "$noun" ]; then noun="$w"; else verb="$w"; break; fi ;;
    esac
  done
  [ -n "$noun" ] && [ -n "$verb" ] || return 1
  case "$_GUARD_GH_READ_VERBS" in *" $verb "*) return 1 ;; esac
  return 0
}
# owner/name of a remote URL, in any spelling: git@host:o/n.git, https://host/o/n, ssh://git@host:22/o/n
_guard_ro_slug() { # <url> -> owner/name
  local u="${1%.git}"
  case "$u" in *://*) u="${u#*://}"; u="${u#*/}" ;; *@*:*) u="${u#*:}" ;; esac
  printf '%s' "${u%/}"
}
# Does a word of the piece name owner/name: as itself, in a URL or an API path (.../owner/name/...), or as the value of --repo,
# -R, -r or GH_REPO. Case does not matter (GitHub's owner and name are not case-sensitive), so both sides are lowercased
_guard_ro_names() { # <owner/name> <segment> -> 0 when a word names it
  local s="${1,,}" t
  local -a w
  [ -n "$s" ] || return 1
  read -r -d '' -a w <<< "${2,,}"
  for t in "${w[@]}"; do
    t="${t#--repo=}"; t="${t#-r=}"; t="${t#gh_repo=}"; t="${t%.git}"
    case "$t" in "$s"|"$s"/*|*/"$s"|*/"$s"/*|*:"$s"|*:"$s"/*) return 0 ;; esac
  done
  return 1
}
# A piece of a command without its leading VAR=value words (GIT_DIR=x git push is a push); a quoted value may hold spaces
_guard_ro_strip() { # <segment> -> the command
  local seg="$1" re="^[A-Za-z_][A-Za-z0-9_]*=(\"[^\"]*\"|'[^']*'|[^[:space:]]*)[[:space:]]+(.*)$"
  while [[ "$seg" =~ $re ]]; do seg="${BASH_REMATCH[2]}"; done
  printf '%s' "$seg"
}
# Is a command piece a gh, tea or curl write to a forge?
_guard_ro_is_write() { # <command> -> 0 when it writes
  case "$1" in
    gh\ api|gh\ api\ *) _guard_gh_api_writes "$1" ;;
    gh\ *) _guard_ro_gh_write "$1" ;;
    tea\ *) _guard_tea_writes "$1" ;;
    curl|curl\ *) _guard_curl_writes "$1" ;;
    *) return 1 ;;
  esac
}
# A git command's global options, those before its verb: _GGD the directory it runs in (-C, --git-dir and --work-tree move it
# from <base>; '?' when one cannot be told), _GGC its -c and --config-env options as given, _GGV its verb and _GGA the words
# after the verb. 1 when it has no verb.
_guard_git_cmd() { # <command> <base>
  local -a t
  local i w dir="$2"
  read -r -a t <<< "$1"
  _GGC=(); _GGV=""; _GGA=()
  for ((i = 1; i < ${#t[@]}; i++)); do
    w="${t[i]}"
    case "$w" in
      -C|--git-dir|--work-tree) if _guard_norm "$dir" "${t[i+1]:-}"; then dir="$_GN"; else dir='?'; fi; i=$((i + 1)) ;;
      --git-dir=*|--work-tree=*) if _guard_norm "$dir" "${w#*=}"; then dir="$_GN"; else dir='?'; fi ;;
      -c|--config-env) _GGC+=("$w" "${t[i+1]:-}"); i=$((i + 1)) ;;
      --config-env=*) _GGC+=("$w") ;;
      --namespace) i=$((i + 1)) ;;
      -*) ;;
      *) _GGV="$w"; _GGA=("${t[@]:i+1}"); break ;;
    esac
  done
  _GGD="$dir"
  [ -n "$_GGV" ]
}
# git push's directory (_guard_git_cmd): 0 and the directory on stdout when the piece is a git push; 1 when it is not
_guard_git_push_dir() { # <command> <base> -> 0 and the directory
  _guard_git_cmd "$1" "$2" && [ "$_GGV" = push ] || return 1
  printf '%s' "$_GGD"
}
# WHERE A PUSH GOES, as git works it out in the push's own checkout: the remote it names - its first word that is no option
# (the values of -o, --push-option, --receive-pack and --exec skipped), or --repo's - and when it names none, the remote git
# pushes to (the branch's pushRemote, remote.pushDefault, the branch's remote, else origin). That remote's pushurls, each with
# url.<base>.insteadOf applied; with none, its urls rewritten by pushInsteadOf where one applies, else by insteadOf (git's
# own order, remote.c). A name no remote has stands for a url or a path, rewritten the same way. The config is git's own
# read of it there - every scope, the push's -c options included, so a remote that only a -c option gives counts (git
# remote get-url --push would not see one); _guard_ro_scan_now puts in -c options what a write earlier on the line changed.
# '?' when the remote is a variable, or --config-env takes config from the environment. Where git cannot run - a checkout
# the line has yet to make - the config is read from no checkout (the user's and the -c options). One git call per remote
# (two for a push naming none), memoised per guard call.
_guard_push_remote_urls() { # <dir> <push command> -> _GPU: the urls, one a line, or '?'
  local dir="$1" r="" repo="" i w key
  _GPU=""
  _guard_git_cmd "$2" / && [ "$_GGV" = push ] || return 0
  for ((i = 0; i < ${#_GGA[@]}; i++)); do
    w="${_GGA[i]}"
    case "$w" in
      --) r="${_GGA[i+1]:-}"; break ;;
      -o|--push-option|--receive-pack|--exec) i=$((i + 1)) ;;
      --repo) repo="${_GGA[i+1]:-}"; i=$((i + 1)) ;;
      --repo=*) repo="${w#--repo=}" ;;
      -*) ;;
      *) r="$w"; break ;;
    esac
  done
  [ -n "$r" ] || r="$repo"
  case "$r ${_GGC[*]}" in *'$'*|*'`'*|*--config-env*) _GPU='?'; return 0 ;; esac
  key="remote"$'\x1f'"$dir"$'\x1f'"${_GGC[*]}"$'\x1f'"$r"
  if [ -z "${_GRO_MEMO[$key]+x}" ]; then _GRO_MEMO[$key]="$(_guard_push_urls_now "$dir" "$r" "${_GGC[@]}")"; fi
  _GPU="${_GRO_MEMO[$key]}"
}
_guard_push_urls_now() { # <dir> <remote, url, path or nothing> <git -c options...> -> the urls git pushes to (see _guard_push_remote_urls)
  local dir="$1" r="$2" cfg line k v
  local -a urls=() pushurls=() ins=() insb=() pins=() pinsb=() out=()
  shift 2
  cfg="$(git -C "$dir" "$@" config --get-regexp '^(remote|url)\.' 2>/dev/null)"
  [ $? -le 1 ] || cfg="$(git -C / "$@" config --get-regexp '^(remote|url)\.' 2>/dev/null)"
  if [ -z "$r" ]; then
    r="$(git -C "$dir" "$@" for-each-ref --format='%(if)%(HEAD)%(then)%(push:remotename)%(end)' refs/heads/ 2>/dev/null)"
    r="${r//$'\n'/}"
    if [ -z "$r" ]; then
      while read -r k v; do [ "$k" != remote.pushdefault ] || r="$v"; done <<< "$cfg"
    fi
    [ -n "$r" ] || r=origin
  fi
  while IFS= read -r line; do
    k="${line%% *}"; v="${line#"$k"}"; v="${v# }"
    case "$k" in
      "remote.$r.url") urls+=("$v") ;;
      "remote.$r.pushurl") pushurls+=("$v") ;;
      url.*.pushinsteadof) pins+=("$v"); k="${k#url.}"; pinsb+=("${k%.pushinsteadof}") ;;
      url.*.insteadof) ins+=("$v"); k="${k#url.}"; insb+=("${k%.insteadof}") ;;
    esac
  done <<< "$cfg"
  # a name no remote has is a url or a path in its place; a plain word that is neither (a typo) gives nothing
  if [ "${#urls[@]}" -eq 0 ] && [ "${#pushurls[@]}" -eq 0 ]; then
    case "$r" in *:*|*/*|.|..) urls=("$r") ;; *) return 0 ;; esac
  fi
  if [ "${#pushurls[@]}" -gt 0 ]; then
    for v in "${pushurls[@]}"; do _guard_url_alias "$v" ins insb; out+=("$_GUA"); done
  else
    for v in "${urls[@]}"; do _guard_url_alias "$v" pins pinsb; [ "$_GUA_HIT" = 0 ] || out+=("$_GUA"); done
    if [ "${#out[@]}" -eq 0 ]; then
      for v in "${urls[@]}"; do _guard_url_alias "$v" ins insb; out+=("$_GUA"); done
    fi
  fi
  printf '%s\n' "${out[@]}"
}
# A url rewritten by the longest of the values (url.<base>.insteadOf or pushInsteadOf) that starts it, to that value's base:
# _GUA, and _GUA_HIT 1 when one did (git's alias_url)
_guard_url_alias() { # <url> <values: an array's name> <their bases: an array's name>
  local -n _gua_v="$2" _gua_b="$3"
  local i best=-1 len=-1
  for i in "${!_gua_v[@]}"; do
    [[ "$1" == "${_gua_v[i]}"* ]] && [ "${#_gua_v[i]}" -gt "$len" ] && { best="$i"; len="${#_gua_v[i]}"; }
  done
  if [ "$best" -ge 0 ]; then _GUA="${_gua_b[best]}${1:len}"; _GUA_HIT=1; else _GUA="$1"; _GUA_HIT=0; fi
}
# A GIT COMMAND THAT CHANGES WHERE A LATER PUSH GOES: a remote added or its url set (git remote add|set-url, git config
# remote.<name>.url|pushurl), remote.pushDefault, a branch's pushRemote or remote, url.<base>.insteadOf|pushInsteadOf, or a
# clone (its origin's url, and the config it is given). _GGO is that change as git -c options, which a push after it on the
# line reads first (_guard_push_remote_urls). A value set this way is added to the ones the checkout has, even where git
# would replace them, so a push is refused when either reaches a read-only repo. 0 when it is such a change; 2 when it is one
# the guard cannot follow - a remote renamed, a url deleted, a key unset, a section renamed or removed, an include, an edit,
# a file of its own, a value it cannot read - with _GGW saying which, for the refusal; 1 when it is none.
_guard_git_route() { # <command>
  local i w key="" val="" push=0 op=set file=0 origin=origin url=""
  local -a a n=() cfg=()
  _GGO=(); _GGW=""
  _guard_git_cmd "$1" / || return 1
  a=("${_GGA[@]}")
  case "$_GGV" in
    remote)
      # remote's own options (-v, --verbose) may come before its subcommand
      while [[ "${a[0]:-}" == -* ]]; do a=("${a[@]:1}"); done
      case "${a[0]:-}" in
        add|set-url) ;;
        rename|mv) _GGW="renames a remote (git remote ${a[0]})"; return 2 ;;
        *) return 1 ;;
      esac
      for ((i = 1; i < ${#a[@]}; i++)); do
        case "${a[i]}" in
          -t|-m) i=$((i + 1)) ;;
          --push) push=1 ;;
          --delete) _GGW="deletes a remote's url (git remote set-url --delete)"; return 2 ;;
          -*) ;;
          *) n+=("${a[i]}") ;;
        esac
      done
      [ "${#n[@]}" -ge 2 ] || return 1
      key="remote.${n[0]}.url"; [ "$push" = 0 ] || key="remote.${n[0]}.pushurl"
      val="${n[1]}" ;;
    config)
      for ((i = 0; i < ${#a[@]}; i++)); do
        w="${a[i]}"
        case "$w" in
          --get|--get-all|--get-regexp|--get-urlmatch|--get-color|--get-colorbool|-l|--list|get|list) return 1 ;;
          -e|--edit|edit) _GGW="opens git's config in an editor (git config --edit)"; return 2 ;;
          --unset|--unset-all|unset) op=unset ;;
          --rename-section|--remove-section|rename-section|remove-section) op=section ;;
          -f|--file|--blob) file=1; i=$((i + 1)) ;;
          --file=*|--blob=*) file=1 ;;
          --type|--default|--comment|--value) i=$((i + 1)) ;;
          -*|set) ;;
          *) if [ -z "$key" ]; then key="$w"; elif [ -z "$val" ]; then val="$w"; fi ;;
        esac
      done
      if [ "$op" = section ]; then
        case "${key,,}" in remote|remote.*|url.*|branch.*|include|includeif.*) _GGW="renames or removes the config section $key"; return 2 ;; esac
        return 1
      fi
      case "${key,,}" in
        remote.*.url|remote.*.pushurl|remote.pushdefault|branch.*.pushremote|branch.*.remote|url.*.insteadof|url.*.pushinsteadof) ;;
        include.path|includeif.*.path) [ "$op" = set ] && [ -z "$val" ] && return 1; _GGW="changes a config include ($key)"; return 2 ;;
        *) return 1 ;;
      esac
      if [ "$op" = unset ]; then _GGW="unsets $key (git config --unset)"; return 2; fi
      [ "$file" = 0 ] || { _GGW="writes $key to a config file of its own (--file or --blob)"; return 2; }
      [ -n "$val" ] || return 1 ;;
    clone)
      for ((i = 0; i < ${#a[@]}; i++)); do
        w="${a[i]}"
        case "$w" in
          -o|--origin) origin="${a[i+1]:-}"; i=$((i + 1)) ;;
          --origin=*) origin="${w#--origin=}" ;;
          -c|--config) cfg+=(-c "${a[i+1]:-}"); i=$((i + 1)) ;;
          --config=*) cfg+=(-c "${w#--config=}") ;;
          -b|--branch|-u|--upload-pack|--reference|--reference-if-able|--separate-git-dir|--depth|--shallow-since|--shallow-exclude|--template|-j|--jobs|--filter|--server-option|--bundle-uri|--ref-format) i=$((i + 1)) ;;
          -*) ;;
          *) url="$w"; break ;;
        esac
      done
      [ -n "$url" ] || return 1
      key="remote.$origin.url"; val="$url" ;;
    *) return 1 ;;
  esac
  case "$key $val ${cfg[*]}" in *'$'*|*'`'*) _GGW="sets $key to a value only the shell works out"; return 2 ;; esac
  _GGO=(-c "$key=$val" "${cfg[@]}")
}
# A push is judged against the environment and files as they are before
# the call. A bare variable name can be a shell write target (read, for,
# printf -v, ...); no list of writers covers every shell or program.
# Quoted prose is data, not a write (`git commit -m 'read HOME docs'`): the
# assignment, file and writer checks read the line with each quoted string
# that holds a blank taken out (_guard_ro_blank_prose).
_guard_ro_env_var() { # <commands> -> _GEVR: possible variable or config change
  local ln re='(^|[^$A-Za-z0-9_])(GIT_[A-Za-z0-9_]*|HOME|XDG_CONFIG_HOME)([^A-Za-z0-9_]|$)'
  local file='(^|[^[:alnum:]_])([.]git/(worktrees/[^/[:space:]]+/)?config|config[.]worktree|[.]gitconfig|git/config|/etc/gitconfig)([^[:alnum:]_]|$)'
  local assignment='(^|[[:space:]])(GIT_[A-Za-z0-9_]*|HOME|XDG_CONFIG_HOME)\+?='
  local writer='(^|[[:space:]])(for|select|read|readarray|mapfile|export|unset|declare|typeset|local|readonly|let|printf[[:space:]]+-v)([[:space:]]|$)'
  _GEVR=""
  while IFS= read -r ln; do
    # A reader can still redirect its output, and printf -v assigns a name.
    if [[ "$ln" =~ $_GUARD_RO_READER && "$ln" != *'>'* && ! "$ln" =~ $writer ]]; then continue; fi
    _guard_ro_blank_prose "$ln"; ln="$_GBP"
    if [[ "$ln" =~ $assignment ]]; then _GEVR="${BASH_REMATCH[2]}"; return 0; fi
    ln="${ln//\'/}"; ln="${ln//\"/}"
    if [[ "$ln" =~ $file ]]; then _GEVR=file; return 0; fi
    if [[ "$ln" =~ $writer && "$ln" =~ $re ]]; then _GEVR="${BASH_REMATCH[2]}"; return 0; fi
  done <<< "$1"
  return 1
}
# A command that only reads or shows what it is given (no redirect of its own)
_GUARD_RO_READER='^[[:space:]]*((command|builtin)[[:space:]]+)?([^[:space:]]*/)?(cat|ls|grep|echo|printf)([[:space:]]|$)'
# A command line with each quoted string that holds a blank replaced by `_` - prose, as a commit message or a title is -
# unless it is code (a shell's -c string, su, flock or script -c, eval, ssh, watch: the lexer's own test) or holds a $( or a
# backquote, whose commands run. A quoted single word stays: it may be a path (".git/config", "$HOME/.gitconfig").
_guard_ro_blank_prose() { # <line> -> _GBP
  local s="$1" out="" q
  local re=$'^([^\'"]*)(\'[^\']*\'|"([^"\\\\]|\\\\.)*")(.*)$'
  local code='(^|[^A-Za-z0-9_.-])((ba|z|da|k|mk|a)?sh([[:space:]].*)?[[:space:]]-[A-Za-z]*c|(su|flock|script)([[:space:]].*)?[[:space:]](-[A-Za-z]*c|--command)|(eval|ssh|watch)([[:space:]]|$))'
  while [[ "$s" =~ $re ]]; do
    out+="${BASH_REMATCH[1]}"; q="${BASH_REMATCH[2]}"; s="${BASH_REMATCH[4]}"
    if [[ "$q" == *[[:space:]]* && "$q" != *'$('* && "$q" != *'`'* && ! "${out//[\'\"]/}" =~ $code ]]; then q=_; fi
    out+="$q"
  done
  _GBP="$out$s"
}
# A CHECKOUT THE LINE MAKES OR MOVES, whose remotes the guard cannot read before it exists: cp's or mv's destination (a
# copy carries its config), git worktree add's path or worktree move's new one (a worktree shares its repository's config),
# git clone's directory. _GNT is the path, from <base>; ? when the shell works it out. 1 when the piece makes none.
_guard_ro_new_target() { # <command piece> <base directory>
  local base="$2" w="" td="" i
  local -a t p=()
  _GNT=""
  case "$1" in cp\ *|mv\ *|git\ *) ;; *) return 1 ;; esac
  read -r -a t <<< "$1"
  case "${t[0]}" in
    cp|mv)
      for ((i = 1; i < ${#t[@]}; i++)); do
        case "${t[i]}" in
          -t|--target-directory) td="${t[i+1]:-}"; break ;;
          --target-directory=*) td="${t[i]#*=}"; break ;;
          -S|--suffix) i=$((i + 1)) ;;
          -*) ;;
          *) p+=("${t[i]}") ;;
        esac
      done
      if [ -n "$td" ]; then w="$td"; else [ "${#p[@]}" -ge 2 ] || return 1; w="${p[${#p[@]}-1]}"; fi ;;
    git)
      _guard_git_cmd "$1" "$base" || return 1
      base="$_GGD"; t=("${_GGA[@]}")
      case "$_GGV" in
        worktree)
          case "${t[0]:-}" in add|move) ;; *) return 1 ;; esac
          for ((i = 1; i < ${#t[@]}; i++)); do
            case "${t[i]}" in
              -b|-B|--reason) i=$((i + 1)) ;;
              -*) ;;
              *) p+=("${t[i]}") ;;
            esac
          done
          if [ "${t[0]}" = add ]; then w="${p[0]:-}"; else w="${p[1]:-}"; fi ;;
        clone)
          for ((i = 0; i < ${#t[@]}; i++)); do
            case "${t[i]}" in
              -o|--origin|-c|--config|-b|--branch|-u|--upload-pack|--reference|--reference-if-able|--separate-git-dir|--depth|--shallow-since|--shallow-exclude|--template|-j|--jobs|--filter|--server-option|--bundle-uri|--ref-format) i=$((i + 1)) ;;
              -*) ;;
              *) p+=("${t[i]}") ;;
            esac
          done
          [ "${#p[@]}" -ge 1 ] || return 1
          w="${p[1]:-}"
          if [ -z "$w" ]; then w="${p[0]%/}"; w="${w%.git}"; w="${w##*[/:]}"; fi ;;
        *) return 1 ;;
      esac ;;
  esac
  [ -n "$w" ] || return 1
  _GNT='?'
  _guard_norm "$base" "$w" && _GNT="$_GN"
  return 0
}
# The read-only repo a directory and a command piece reach (above): its name and 0. A directory that cannot be told, in a
# workspace with such a repo, is '?' and 0. Otherwise 1. <segment>, when given, is the piece with its leading assignments
# (GH_REPO=x gh ...), which name a repo too. A push also reaches the repos whose urls its remote has in that directory.
_guard_read_only_reach() { # <dir> <command> [<segment>] -> 0 and _GRR (the name), or 1 with _GRR empty; memoised per guard call
  local dir="$1" seg="$2" named="${3:-$2}" key
  key="reach"$'\x1f'"$dir"$'\x1f'"$seg"$'\x1f'"$named"
  if [ -z "${_GRO_MEMO[$key]+x}" ]; then _guard_read_only_reach_fresh "$dir" "$seg" "$named"; _GRO_MEMO[$key]="$_GRR"; fi
  _GRR="${_GRO_MEMO[$key]}"
  [ -n "$_GRR" ]
}
_guard_read_only_reach_fresh() { # <dir> <command> <segment> -> _GRR: the name, ? or empty (the reach itself, from the workspaces' rows read once per guard call)
  local dir="$1" seg="$2" named="$3" rurls="" unk=0 wsd name url rows here any=0
  local -a wsds=()
  if [[ "$seg" == git\ * ]]; then
    _guard_push_remote_urls "$dir" "$seg"; rurls="$_GPU"
    if [ "$rurls" = '?' ]; then unk=1; rurls=""; fi
    rurls="${rurls//$'\n'/ }"
  fi
  # a graphql mutation names its target by node id, which no read of the command maps to a repo: judged from an unknown place
  if [[ "${seg,,}" == "gh api "* && "${seg,,}" == *graphql* && "${seg,,}" == *mutation* ]]; then unk=1; fi
  _GRR=""
  [[ "${CEL_WORKSPACE:-}" == /* && -f "$CEL_WORKSPACE/workspace.yaml" ]] && wsds+=("$CEL_WORKSPACE")
  _guard_ro_here "$dir"; here="$_GHE"
  [ -n "$here" ] && wsds+=("$here")
  [ "${#wsds[@]}" -gt 0 ] || return 1
  for wsd in "${wsds[@]}"; do
    _guard_ro_rows_of "$wsd"
    [[ "$_GRW" == ok* ]] || { _GRR='?'; return 0; }
    rows="${_GRW#ok$'\x1f'}"
    [ -n "$rows" ] && any=1
    while IFS=$'\t' read -r name url; do
      [ -n "$name" ] || continue
      if [ "$wsd" = "$here" ] && [ "$name" = "$_GHR" ]; then _GRR="$name"; return 0; fi
      if _guard_ro_names "$(_guard_ro_slug "$url")" "$named"; then _GRR="$name"; return 0; fi
      if [ -n "$rurls" ] && _guard_ro_names "$(_guard_ro_slug "$url")" "$rurls"; then _GRR="$name"; return 0; fi
    done <<< "$rows"
  done
  { [ "$dir" = '?' ] || [ "$unk" = 1 ]; } && [ "$any" = 1 ] && { _GRR='?'; return 0; }
  return 1
}
# A write reaches a read-only repo BY NAME, for _guard_folder: the line as written (its commands, $2), then spelt out, then with
# each substitution's absolute path. A substitution whose text names one refuses the line whatever its value. An unknown
# directory or remote is judged by _guard_read_only_final, so a name that a later step resolves wins - except the one a GIT_
# assignment makes, which no value changes, and is refused here.
_guard_read_only_write() { # <the line as written> <its commands> -> 0 and _GUARD_RO_REPO when a write reaches one by name, memoised per guard call
  local text="${2-$1}" key rc caps
  _guard_ro_may_write "$text" || return 1
  key="write"$'\x1f'"${_GRO_DEPTH:-0}"$'\x1f'"$text"
  if [ -n "${_GRO_MEMO[$key]+x}" ]; then rc="${_GRO_MEMO[$key]%%$'\x1f'*}"; _GUARD_RO_REPO="${_GRO_MEMO[$key]#*$'\x1f'}"; return "$rc"; fi
  caps="${_GRO_CAPS:-0}"
  _guard_read_only_write_now "$1" "$text"; rc=$?
  [ "${_GRO_CAPS:-0}" = "$caps" ] && _GRO_MEMO[$key]="$rc"$'\x1f'"${_GUARD_RO_REPO:-}"
  return "$rc"
}
_guard_read_only_write_now() { # <the line as written> <its commands> -> the judgement itself (see _guard_read_only_write)
  local text="$2"
  if [[ "$text" == *'$('* || "$text" == *'`'* ]]; then
    if _guard_ro_subst_names "$text"; then _GUARD_RO_REPO="$_GRS"; return 0; fi
    _guard_ro_in_subst "$text" && return 0
  fi
  _guard_lines_memo "$text"; _guard_ro_scan "$_GLN" || return 1
  # a place the line leaves unknown waits for the spelt line (_guard_read_only_final) when the text has a variable or a substitution
  # that spelling or a path could resolve; with none, nothing can change it, so it is refused here (and an unreadable workspace.yaml,
  # or a GIT_ assignment, is always refused)
  if [[ "$_GRO" == '?'* ]] && [ "$_GRO_STATIC" != 1 ] && [[ "$text" != *'$'* && "$text" != *'`'* ]]; then _GUARD_RO_REPO="$_GRO"; return 0; fi
  { [[ "$_GRO" != '?'* ]] || [ "$_GRO_STATIC" = 1 ] || [[ "$text" != *'$'* && "$text" != *'`'* ]]; } || return 1
  _GUARD_RO_REPO="$_GRO"; return 0
}
# A write whose directory or remote the spelt line leaves unknown: refused, since the guard cannot tell which repo it reaches. Only a
# line with a variable or a substitution gets here: a variable it does not set stays unknown, the mark xargs -I puts on each path
# stays unknown, and a substitution gives no absolute path to resolve it by (its value is then unknown, as an unset variable's is). A
# substitution that does give one is judged by that path in _guard_folder, and is not unknown here.
_guard_read_only_final() { # <commands> -> 0 and _GUARD_RO_REPO when the spelt line has such a write, memoised per guard call
  local key="final"$'\x1f'"$1" rc
  if [ -n "${_GRO_MEMO[$key]+x}" ]; then rc="${_GRO_MEMO[$key]%%$'\x1f'*}"; _GUARD_RO_REPO="${_GRO_MEMO[$key]#*$'\x1f'}"; return "$rc"; fi
  _guard_read_only_final_now "$1"; rc=$?
  _GRO_MEMO[$key]="$rc"$'\x1f'"${_GUARD_RO_REPO:-}"
  return "$rc"
}
_guard_read_only_final_now() { # <commands> -> the judgement itself (see _guard_read_only_final)
  local sp
  _guard_spell "$1"; sp="$_GSP"
  if [[ "$sp" == *'$('* || "$sp" == *'`'* ]]; then
    _guard_subst_candidates "$1"
    if [ "${#_GSC[@]}" -eq 0 ]; then _guard_subst_replace "$sp" "$_GUARD_U"; sp="$_GSR"; fi
  fi
  [ "$sp" != "$1" ] || return 1
  _guard_lines_memo "$sp"; _guard_ro_scan "$_GLN" || return 1
  _GUARD_RO_REPO="$_GRO"; return 0
}
# THE TRIPWIRE READS THE LINE ONCE (_guard_ro_env_var): whether it can change HOME, a GIT_* or a git config file is a fact of
# the whole line, not of the text one pass of the rule reads. Spelling a line out takes its quotes off, so a commit message
# would read as commands; the tripwire reads the line's commands with quoted prose blanked, and that text spelt out too (a
# variable the spelling resolves still counts). guard_classify sets it for the read-only rule; unset, a scan reads its own.
_guard_ro_trip_text() { # <commands> -> _GRO_TRIPTEXT
  local ln bl=""
  while IFS= read -r ln; do _guard_ro_blank_prose "$ln"; bl+="$_GBP"$'\n'; done <<< "$1"
  bl="${bl%$'\n'}"
  _guard_spell "$bl"
  _GRO_TRIPTEXT="$bl"; [ "$_GSP" = "$bl" ] || _GRO_TRIPTEXT+=$'\n'"$_GSP"
}
# Read alias data, never run it. Git resolves the alias in the checkout
# selected by -C, with command config taking precedence. Keep those options
# and the caller's arguments when handing the push to the usual remote check.
# A builtin verb has no alias (git ignores one). An alias --config-env could
# give, from the environment the guard's own git cannot read, may be a push,
# and so may a chain longer than the guard follows (git has no depth limit):
# both are a push from a place that cannot be told.
_guard_ro_alias_push() { # <git command> <base directory>
  local line="$1" dir="$2" value key cfg arg depth base
  local -a opts
  for ((depth=0; depth<16; depth++)); do
    base="$dir"
    _guard_git_cmd "$line" "$base" || return 0
    dir="$_GGD"
    if [ "$_GGV" = push ]; then
      if ((depth)); then _GRP_SEG+=("$line"); _GRP_DIRS+=("$base"); fi
      return 0
    fi
    case "$_GUARD_GIT_COMMON" in *" $_GGV "*) return 0 ;; esac
    [[ "$_GGV" =~ ^[[:alnum:]_.-]+$ ]] || return 0
    _guard_ro_has_any "$dir" || return 0
    _guard_git_builtin "$_GGV" && return 0
    case " ${_GGC[*]} " in *' --config-env'*) _GRP_SEG+=('git push'); _GRP_DIRS+=('?'); return 0 ;; esac
    opts=(); cfg=''
    for arg in "${_GGC[@]}"; do opts+=("${arg//$'\x1c'/ }"); cfg+=" $arg"; done
    key="alias"$'\x1f'"$dir"$'\x1f'"$cfg"$'\x1f'"$_GGV"
    if [ -z "${_GRO_MEMO[$key]+x}" ]; then
      _GRO_MEMO[$key]="$(git -C "$dir" "${opts[@]}" config --get "alias.$_GGV" 2>/dev/null || :)"
    fi
    value="${_GRO_MEMO[$key]}"
    [ -n "$value" ] || return 0
    if [[ "$value" == '!'* ]]; then
      value="${value#!}"
      value="${value% \"\$@\"}"; value="${value% \$@}"
      # For compound shell aliases do not guess which directory the push uses.
      if [[ "$value" == *push* && ( "$value" != git\ * || "$value" == *[';&|']* || "$value" == *$'\n'* ) ]]; then
        _GRP_SEG+=('git push'); _GRP_DIRS+=('?'); return 0
      fi
      [[ "$value" == git\ * ]] || return 0
      value="${value#git }"
    fi
    value="${value//\'/}"; value="${value//\"/}"
    line="git$cfg $value ${_GGA[*]}"
  done
  _GRP_SEG+=('git push'); _GRP_DIRS+=('?')
}
# Is a git verb one of git's builtins, which no alias can stand for? The common ones without a process; the rest from
# `git --list-cmds=builtins`, once per guard call (an empty list makes no verb a builtin, so every alias is still read).
_GUARD_GIT_COMMON=' status log diff show config remote add checkout fetch commit branch rev-parse push worktree stash rebase merge tag reset ls-files ls-remote cat-file symbolic-ref for-each-ref describe blame grep clean mv rm restore switch cherry-pick revert init clone notes reflog show-ref rev-list merge-base apply am format-patch shortlog archive gc fsck pull '
_guard_git_builtin() { # <verb>
  case "$_GUARD_GIT_COMMON" in *" $1 "*) return 0 ;; esac
  [ -n "${_GRO_MEMO[builtins]+x}" ] || _GRO_MEMO[builtins]=" $(git --list-cmds=builtins 2>/dev/null | tr '\n' ' ') "
  [[ "${_GRO_MEMO[builtins]}" == *" $1 "* ]]
}
# Does a read-only repo count here: the agent's workspace (CEL_WORKSPACE), or the one that holds <dir>, has one, or has a
# workspace.yaml that cannot be read (fail closed)? The early out that spares a line in other workspaces any alias read: the
# agent's own workspace is read first (once per guard call), and a directory in its folder is that workspace's, so the
# checkout's own workspace is looked up only for a directory outside it.
_guard_ro_has_any() { # <dir>
  local w="${CEL_WORKSPACE:-}"
  if [[ "$w" == /* && -f "$w/workspace.yaml" ]]; then
    _guard_ro_rows_of "$w"
    [[ "$_GRW" == ok* && -z "${_GRW#ok$'\x1f'}" ]] || return 0
    case "$1" in "$w"|"$w"/*) return 1 ;; esac
  fi
  [ "$1" != '?' ] || return 1
  _guard_ro_here "$1"
  [ -n "$_GHE" ] || return 1
  _guard_ro_rows_of "$_GHE"
  [[ "$_GRW" == ok* && -z "${_GRW#ok$'\x1f'}" ]] && return 1
  return 0
}
# Can the text write, as the read-only rule reads writes? It names push, gh, tea or curl, or runs a git command whose verb is
# not one of the builtins known without a process (an alias may stand for a push; git ignores an alias that hides a
# builtin). A line of reads - `x=$(git -C <checkout> rev-parse HEAD)` thirty times over - is spared the walk.
_guard_ro_may_write() { # <text>
  local rest="$1" v
  local re='(^|[^[:alnum:]_.-])git[[:space:]]+((-C|-c|--git-dir|--work-tree|--namespace|--config-env)[[:space:]]+[^[:space:]]+[[:space:]]+|-[^[:space:]]*[[:space:]]+)*([^-[:space:];&|()<>][^[:space:];&|()<>]*)'
  [[ "$rest" == *push* || "$rest" == *gh* || "$rest" == *tea* || "$rest" == *curl* ]] && return 0
  [[ "$rest" == *git* ]] || return 1
  while [[ "$rest" =~ $re ]]; do
    v="${BASH_REMATCH[4]}"; rest="${rest#*"${BASH_REMATCH[0]}"}"
    case "$_GUARD_GIT_COMMON" in *" $v "*) ;; *) return 0 ;; esac
  done
  return 1
}

# The pieces of a command the write rule reads, one a line each (_GRP_SEG, and the directories each may run in, _GRP_DIRS): the
# walk's pieces, then each command a find runs with -exec or -ok (in the directories the find runs in), and with -execdir or
# -okdir (in a directory that cannot be told).
_guard_ro_pieces() { # <commands>
  local i k p dirs d cmd="$1" match re="(alias\\.[[:alnum:]_.-]+=)(['\"])([^'\"]*)\\2|(['\"])(alias\\.[[:alnum:]_.-]+=[^'\"]*)\\4"
  local -a t bases
  # The walk removes quotes. Keep a quoted -c alias value one word through it.
  while [[ "$cmd" =~ $re ]]; do
    match="${BASH_REMATCH[0]}"; p="${BASH_REMATCH[1]}${BASH_REMATCH[3]}${BASH_REMATCH[5]}"
    cmd="${cmd%%"$match"*}${p// /$'\x1c'}${cmd#*"$match"}"
  done
  _guard_walk "$cmd"
  _GRP_SEG=(); _GRP_DIRS=()
  for i in "${!_GW_SEG[@]}"; do
    _GRP_SEG+=("${_GW_SEG[i]}"); _GRP_DIRS+=("${_GW_DIRS[i]}")
    p="$(_guard_ro_strip "${_GW_SEG[i]}")"
    if [[ "$p" == git\ * ]]; then
      IFS=$'\t' read -r -a bases <<< "${_GW_DIRS[i]}"
      for d in "${bases[@]}"; do _guard_ro_alias_push "$p" "$d"; done
    fi
    read -r -a t <<< "${_GW_SEG[i]}"
    [ "${t[0]-}" = find ] || continue
    for ((k = 1; k < ${#t[@]}; k++)); do
      case "${t[k]}" in
        -exec|-ok) dirs="${_GW_DIRS[i]}" ;;
        -execdir|-okdir) dirs='?' ;;
        *) continue ;;
      esac
      p=""
      for ((k++; k < ${#t[@]}; k++)); do
        case "${t[k]}" in '\'|'\;'|';'|'+') break ;; esac
        p+="${t[k]} "
      done
      p="$(printf '%s\n' "$p" | _guard_normalise)"
      [ -n "$p" ] || continue
      _GRP_SEG+=("$p"); _GRP_DIRS+=("$dirs")
    done
  done
}
# Does a piece of the commands write: a git push, a forge write (gh, tea, curl) or a gh api write?
_guard_ro_line_writes() { # <commands> -> 0 when one does
  local i bare
  _guard_ro_pieces "$1"
  for i in "${!_GRP_SEG[@]}"; do
    bare="$(_guard_ro_strip "${_GRP_SEG[i]}")"
    if [[ "$bare" == git\ * ]]; then
      _guard_git_push_dir "$bare" / >/dev/null && return 0
    elif _guard_ro_is_write "$bare"; then
      return 0
    fi
  done
  return 1
}
# The read-only repo a write piece of the commands reaches: _GRO is its name, or ? where a write's directory or remote cannot be
# told - followed by the reason when the guard knows it (a GIT_*, HOME or XDG_CONFIG_HOME assignment, a change to a remote it
# does not follow). A name may carry a note for the refusal: \x1d and the change when the line also made one to the remote that
# the guard does not follow, \x1e when the line pointed the remote elsewhere in this push's checkout, \x1c when only in another
# checkout. 0 when either, 1 when none. A git push is judged
# by its own directory (git -C moves it) and by where git sends it from
# there, after what the line itself changed of that earlier (_guard_git_route). A forge write is judged by the words of the
# whole line (its repo may be set by GH_REPO).
_guard_ro_scan() { # <commands> -> 0 when a write reaches a read-only repo, or one whose place cannot be told; _GRO and _GRO_STATIC are set; memoised per guard call
  local key="scan"$'\x1f'"$1" rc rest
  if [ -z "${_GRO_MEMO[$key]+x}" ]; then _guard_ro_scan_now "$1"; rc=$?; _GRO_MEMO[$key]="$rc"$'\x1f'"${_GRO:-}"$'\x1f'"${_GRO_STATIC:-0}"; fi
  rc="${_GRO_MEMO[$key]%%$'\x1f'*}"; rest="${_GRO_MEMO[$key]#*$'\x1f'}"
  _GRO="${rest%%$'\x1f'*}"; _GRO_STATIC="${rest#*$'\x1f'}"
  return "$rc"
}
_guard_ro_scan_now() { # <commands> -> the judgement itself (see _guard_ro_scan)
  local cmd="$1" i seg bare d hit named unk=0 static=0 lvar="" over route=0 rc gvar="" rwhy="" why="" pdir withov="" fresh t k away
  local -a ds ovl=() tg=() cho=() chd=() same cds o
  local config_call=0 config_why='this line may change a git config file, so the push could go to a repo it only reads. Run the push in a call of its own'
  _GRO=""; _GRO_STATIC=0
  _guard_ro_may_write "$cmd" || return 1
  _guard_ro_pieces "$cmd"
  # Read before the walk strips assignments and wrappers. Only a git push
  # below uses this flag, and only a workspace with protected repos objects.
  _guard_ro_env_var "${_GRO_TRIPTEXT:-$cmd}" && lvar="$_GEVR"
  # Git can write the file without naming it. Keep the more specific
  # remote-change refusal below when it already explains the risk.
  for seg in "${_GRP_SEG[@]}"; do
    [[ "$seg" == git\ *config* ]] || continue
    _guard_git_cmd "$seg" / && [ "$_GGV" = config ] || continue
    case " ${_GGA[*]} " in
      *' --get'*|*' --list '*|*' -l '*|*' get '*|*' list '*) continue ;;
    esac
    config_call=1
  done
  # A bare config or config.worktree written in a .git folder (a bare repository's, or a worktree's under .git/worktrees)
  # is git's config: `cd .git && printf x >> config`. A command that only reads it is not
  if [ -z "$lvar" ]; then
    local cfgw='(^|[[:space:]>])config([.]worktree)?([[:space:]]|$)'
    for i in "${!_GRP_SEG[@]}"; do
      seg="${_GRP_SEG[i]}"
      [[ "$seg" =~ $cfgw ]] || continue
      [[ "$seg" =~ $_GUARD_RO_READER && "$seg" != *'>'* ]] && continue
      IFS=$'\t' read -r -a ds <<< "${_GRP_DIRS[i]}"
      for d in "${ds[@]}"; do
        case "$d" in *.git|*/.git/worktrees/*) [[ "$d" == */.git/worktrees/*/* ]] || { lvar=file; break 2; } ;; esac
      done
    done
  fi
  # A variable or file that moves git's config (GIT_CONFIG_PARAMETERS, GIT_CONFIG_COUNT and its KEY_n and VALUE_n, HOME,
  # XDG_CONFIG_HOME, a config file) can give git an alias the guard's own git cannot read: a git command whose verb is no
  # builtin may then be a push, from a place that cannot be told
  if [ -n "$lvar" ]; then
    for i in "${!_GRP_SEG[@]}"; do
      bare="$(_guard_ro_strip "${_GRP_SEG[i]}")"
      [[ "$bare" == git\ * ]] && _guard_git_cmd "$bare" / && ! _guard_git_builtin "$_GGV" || continue
      _GRP_SEG+=('git push'); _GRP_DIRS+=('?'); break
    done
  fi
  for i in "${!_GRP_SEG[@]}"; do
    seg="${_GRP_SEG[i]}"; bare="$(_guard_ro_strip "$seg")"
    IFS=$'\t' read -r -a ds <<< "${_GRP_DIRS[i]}"
    # a checkout the line makes or moves (cp, mv, git worktree add, git clone): a push from it, or below it, is judged below
    for d in "${ds[@]}"; do _guard_ro_new_target "$bare" "$d" && tg+=("$_GNT"); done
    if [[ "$bare" == git\ * ]]; then
      # a change to where a push goes, earlier on the line, only ever adds to where the push may go: the guard cannot tell which
      # checkout it changed (another one, a cd's, eval's) or whether it ran (&& and || skip, a command fails), so the push is
      # judged with its checkout's config as it is and again with the change as the push's own -c option, refused if either
      # reaches a read-only repo
      _guard_git_route "$bare"; rc=$?
      if [ "$rc" = 0 ]; then
        ovl+=("${_GGO[@]}"); cho+=("${_GGO[*]}")
        _guard_ro_change_dirs "$bare" "${ds[@]}"; chd+=("$_GCD")
        continue
      fi
      if [ "$rc" = 2 ]; then route=1; [ -n "$rwhy" ] || rwhy="$_GGW"; continue; fi
      _guard_git_push_dir "$bare" / >/dev/null || continue
      withov=""
      [ "${#ovl[@]}" -eq 0 ] || withov="git ${ovl[*]} ${bare#git }"
      named="$seg"
    else
      _guard_ro_is_write "$bare" || continue
      named="$cmd"
    fi
    over=0
    if [[ "$bare" == git\ * ]] && [ -n "$lvar" ]; then gvar="$lvar"; ds=('?'); over=1; fi
    for d in "${ds[@]}"; do
      if [[ "$bare" == git\ * ]]; then
        _guard_git_cmd "$bare" "$d"; pdir="$_GGD"
        [ "$over" = 0 ] || pdir='?'
        _guard_read_only_reach "$pdir" "$bare" "$named"; hit="$_GRR"
        if [ -n "$withov" ] && { [ -z "$hit" ] || [ "$hit" = '?' ]; } && _guard_read_only_reach "$pdir" "$withov" "$named"; then
          [ -n "$hit" ] && [ "$_GRR" = '?' ] || hit="$_GRR"
        fi
        if [ "$hit" = '?' ] && [ "$over" = 1 ] && [ -z "$why" ]; then
          if [ "$gvar" = file ]; then
            why="$config_why"
          else printf -v why "$_GUARD_RO_ENV_WHY" "$gvar" "$gvar"; fi
        fi
        # a change earlier on the line that the guard cannot follow may send the push anywhere
        if [ -z "$hit" ] && [ "$route" = 1 ]; then
          _guard_read_only_reach '?' "$bare" "$named"; hit="$_GRR"
          if [ "$hit" = '?' ] && [ -z "$why" ]; then printf -v why "$_GUARD_RO_ROUTE_WHY" "$rwhy"; fi
        fi
        if [ -z "$hit" ] && [ "$config_call" = 1 ] && _guard_read_only_reach '?' - ''; then
          hit='?'; static=1; why="$config_why"
        fi
        # a checkout the line makes or moves, or one that does not exist yet, has remotes the guard cannot read (a worktree
        # shares its repository's config, a copy carries it)
        fresh=0
        if [ "$pdir" != '?' ]; then
          [ -e "$pdir" ] || fresh=1
          # (a target that is a checkout already, as `cp f .` in one, makes none)
          for t in "${tg[@]}"; do
            { [ "$t" = '?' ] || { { [ "$pdir" = "$t" ] || [[ "$pdir" == "$t"/* ]]; } && [ ! -e "$t/.git" ]; }; } && fresh=1
          done
        fi
        if [ -z "$hit" ] && [ "$fresh" = 1 ]; then
          _guard_read_only_reach '?' "$bare" "$named"; hit="$_GRR"
          if [ "$hit" = '?' ] && [ -z "$why" ]; then printf -v why "$_GUARD_RO_NEW_WHY" "$pdir"; fi
        fi
        # refused by name on a line that changes this push's remote: a change the guard does not follow leaves the checkout's url
        # (the refusal names the change, after a \x1d marker); one it does follow but whose urls reach no read-only repo means the
        # name came from the checkout's own url, which the change may point away from - when the change is to this checkout's
        # config, or one the guard cannot tell (a \x1e marker), not when only a change to another checkout's does (\x1c)
        if [ -n "$hit" ] && [ "$hit" != '?' ] && [ "$route" = 1 ]; then
          hit+=$'\x1d'"$rwhy"
        elif [ -n "$hit" ] && [ "$hit" != '?' ] && [ -n "$withov" ]; then
          _guard_push_remote_urls / "$withov"
          if [ -n "$_GPU" ] && [ "$_GPU" != '?' ] && ! _guard_read_only_reach "$pdir" - "${_GPU//$'\n'/ }"; then
            same=()
            for k in "${!cho[@]}"; do
              IFS=$'\t' read -r -a cds <<< "${chd[k]}"
              for t in "${cds[@]}"; do
                _guard_ro_same_config "$t" "$pdir" || continue
                read -r -a o <<< "${cho[k]}"; same+=("${o[@]}"); break
              done
            done
            away=0
            if [ "${#same[@]}" -gt 0 ]; then
              _guard_push_remote_urls / "git ${same[*]} ${bare#git }"
              [ -n "$_GPU" ] && [ "$_GPU" != '?' ] && ! _guard_read_only_reach "$pdir" - "${_GPU//$'\n'/ }" && away=1
            fi
            if [ "$away" = 1 ]; then hit+=$'\x1e'; else hit+=$'\x1c'; fi
          fi
        fi
      else
        _guard_read_only_reach "$d" "$bare" "$named"; hit="$_GRR"
      fi
      if [ -n "$hit" ]; then
        [ "$hit" = '?' ] || { _GRO="$hit"; return 0; }
        unk=1
        if [ "$over" = 1 ]; then static=1; fi
      fi
    done
  done
  [ "$unk" = 1 ] || return 1
  _GRO='?'"$why"; _GRO_STATIC="$static"
}
# The checkouts whose config a change to where pushes go writes (_guard_git_route): the one it runs in (-C moves it), a clone's
# new one, and any one (?) for git config --global or --system. _GCD: them, a tab between.
_guard_ro_change_dirs() { # <the change> <the directories it may run in...>
  local c="$1" d w
  shift
  _GCD=""
  for d in "$@"; do
    _guard_git_cmd "$c" "$d" || continue
    w="$_GGD"
    case "$_GGV" in
      config) case " ${_GGA[*]} " in *' --global '*|*' --system '*) w='?' ;; esac ;;
      clone) _guard_ro_new_target "$c" "$d" && w="$_GNT" ;;
    esac
    _GCD+="${_GCD:+$'\t'}$w"
  done
}
# Do two checkouts read one git config - the same repository (a worktree's is its repository's)? An unknown one (?) may be
# either, so yes; a directory that is no checkout has no config a change could write, so no.
_guard_ro_same_config() { # <dir> <dir>
  local a
  { [ "$1" = '?' ] || [ "$2" = '?' ] || [ "$1" = "$2" ]; } && return 0
  _guard_git_common "$1"; a="$_GGCD"
  _guard_git_common "$2"
  [ -n "$a" ] && [ "$a" = "$_GGCD" ]
}
_guard_git_common() { # <dir> -> _GGCD: its repository's git dir, absolute; empty when it is no checkout. Memoised per guard call
  local key="common"$'\x1f'"$1"
  if [ -z "${_GRO_MEMO[$key]+x}" ]; then _GRO_MEMO[$key]="$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)"; fi
  _GGCD="${_GRO_MEMO[$key]}"
}
# A substitution whose text names a read-only repo, on a line that writes: _GRS is that repo's name (its value need not be worked out,
# so the text alone refuses the line). 1 when no substitution's text names one, or the line does not write.
_guard_ro_subst_names() { # <the line as written> -> _GRS: the name, or ? when a workspace.yaml cannot be read; 1 when none
  _guard_subst_bodies "$1"
  [ "${#_GSB[@]}" -gt 0 ] || return 1
  _guard_subst_replace "$1" x
  _guard_ro_line_writes "$_GSR" || return 1
  _guard_ro_text_names "${_GSB[*]}" || return 1
  _GRS="$_GRT"
}
# A WRITE INSIDE A SUBSTITUTION IS A COMMAND OF ITS OWN. _guard_lines splits a line at each $( and backquote, so a push inside
# one loses the directory a nested substitution gives it (`git -C` and `push` read apart), and a write judged with each
# substitution replaced finds nothing. So each outermost substitution's body is judged as a line of its own, by the same
# rules and folder check the line itself gets (_guard_read_only_write, _guard_folder, then _guard_read_only_final), and its
# own substitutions the same way, at any depth. A backquote's body is read with \\ \` and \$ unescaped first, as bash reads it.
_guard_ro_in_subst_now() { # <text> -> the judgement itself (see _guard_ro_in_subst)
  local k b rc=1
  local -a bodies=()
  _guard_subst_scan "$1" 1
  for k in "${!_GSE_K[@]}"; do
    [ "${_GSE_UP[k]}" -lt 0 ] || continue
    b="${_GSE_BODY[k]}"
    if [ "${_GSE_K[k]}" = b ]; then _guard_bq_unescape "$b"; b="$_GBQ"; fi
    bodies+=("$b")
  done
  # a line nested over _GRO_NEST_CAP substitutions that writes is one the guard does not follow: refused where the workspace has a
  # read-only repo. One that only reads is not refused, at any depth: a read has nothing to judge
  if [ "${#bodies[@]}" -gt 0 ] && [ "$(( ${_GRO_DEPTH:-0} + 1 ))" -gt "$_GRO_NEST_CAP" ]; then
    _guard_ro_deep_writes "$1" || return 1
    _GRO_CAPS=$(( ${_GRO_CAPS:-0} + 1 ))
    _guard_read_only_reach '?' "$1" || return 1
    _GUARD_RO_REPO="$_GRR"; return 0
  fi
  _GRO_DEPTH=$(( ${_GRO_DEPTH:-0} + 1 ))
  for b in "${bodies[@]}"; do
    if _guard_folder _guard_read_only_write _guard_none "$b" "$b" || _guard_read_only_final "$b" || _guard_ro_in_subst "$b"; then rc=0; break; fi
  done
  _GRO_DEPTH=$(( _GRO_DEPTH - 1 ))
  return "$rc"
}
_guard_ro_in_subst() { # <text> -> 0 and _GUARD_RO_REPO when a write in a substitution's body reaches one, or cannot be told; memoised per text and depth
  local key="subst"$'\x1f'"${_GRO_DEPTH:-0}"$'\x1f'"$1" rc caps="${_GRO_CAPS:-0}"
  if [ -n "${_GRO_MEMO[$key]+x}" ]; then rc="${_GRO_MEMO[$key]%%$'\x1f'*}"; _GUARD_RO_REPO="${_GRO_MEMO[$key]#*$'\x1f'}"; return "$rc"; fi
  _guard_ro_in_subst_now "$1"; rc=$?
  [ "${_GRO_CAPS:-0}" = "$caps" ] && _GRO_MEMO[$key]="$rc"$'\x1f'"${_GUARD_RO_REPO:-}"
  return "$rc"
}
# Does a command in the text write, at any depth, by the rule's own test (_guard_ro_line_writes)? Each level is read with its
# substitutions put in as x, so `git -C $(...) push` is still a push, and each substitution's body (a backquote's unescaped)
# the same way. A text the scan cannot read (an open quote or substitution: _GSE_NAIVE) or with a ${ cmd; } in it counts as a
# write: the cap fails closed.
_guard_ro_deep_writes() { # <text> -> 0 when a command in it writes, or it cannot be read
  local k b
  local -a bodies=()
  [[ "$1" =~ \$\{[[:space:]\|] ]] && return 0
  _guard_subst_replace "$1" x 1
  [ "$_GSE_NAIVE" = 0 ] || return 0
  for k in "${!_GSE_K[@]}"; do
    [ "${_GSE_UP[k]}" -lt 0 ] || continue
    b="${_GSE_BODY[k]}"
    if [ "${_GSE_K[k]}" = b ]; then _guard_bq_unescape "$b"; b="$_GBQ"; fi
    bodies+=("$b")
  done
  _guard_ro_line_writes "$_GSR" && return 0
  for b in "${bodies[@]}"; do _guard_ro_deep_writes "$b" && return 0; done
  return 1
}
# A backquote's body as bash reads it: \\, \` and \$ are unescaped, any other backslash is kept (_GBQ).
_guard_bq_unescape() { # <body> -> _GBQ
  local s="$1" out="" c
  if [[ "$s" != *\\* ]]; then _GBQ="$s"; return 0; fi
  while [ -n "$s" ]; do
    c="${s:0:1}"; s="${s:1}"
    if [ "$c" = '\' ] && [ -n "$s" ]; then
      case "${s:0:1}" in '\'|'`'|'$') c="${s:0:1}"; s="${s:1}" ;; esac
    fi
    out+="$c"
  done
  _GBQ="$out"
}
# The read-only repo a text names: by its owner and name (in a URL, an API path, --repo, or GH_REPO=), or by its name as a word
# or a path's last part. The workspaces are CEL_WORKSPACE's and the checkout's own (_GUARD_CWD). Prints the name in _GRT; ? when a
# workspace.yaml cannot be read; 1 when no read-only repo is named.
_guard_ro_text_names() { # <text> -> _GRT, the name; 1 when no read-only repo is named (? when a workspace.yaml cannot be read); memoised per guard call
  local text="$1" key punct="()\`\"'&|;<>"
  # a name that a shell word carries with its punctuation - a nested $(printf %s <path>) leaves its ) on the path - is still that name
  text="${text//[$punct]/ }"
  key="text"$'\x1f'"$text"
  if [ -z "${_GRO_MEMO[$key]+x}" ]; then
    if _guard_ro_text_names_fresh "$text"; then _GRO_MEMO[$key]="0"$'\x1f'"$_GRT"; else _GRO_MEMO[$key]="1"$'\x1f'; fi
  fi
  _GRT="${_GRO_MEMO[$key]#*$'\x1f'}"
  [ "${_GRO_MEMO[$key]%%$'\x1f'*}" = 0 ]
}
_guard_ro_text_names_fresh() { # <text> -> _GRT: the read-only repo a text names, or ? (its workspace.yaml cannot be read); 1 when none
  local text="$1" wsd name url rows
  local -a wsds=()
  [[ "${CEL_WORKSPACE:-}" == /* && -f "$CEL_WORKSPACE/workspace.yaml" ]] && wsds+=("$CEL_WORKSPACE")
  _guard_ro_here "${_GUARD_CWD:-$PWD}"; [ -n "$_GHE" ] && wsds+=("$_GHE")
  for wsd in "${wsds[@]}"; do
    _guard_ro_rows_of "$wsd"
    [[ "$_GRW" == ok* ]] || { _GRT='?'; return 0; }
    rows="${_GRW#ok$'\x1f'}"
    while IFS=$'\t' read -r name url; do
      [ -n "$name" ] || continue
      if _guard_ro_names "$(_guard_ro_slug "$url")" "$text" || _guard_ro_names "$name" "$text"; then _GRT="$name"; return 0; fi
    done <<< "$rows"
  done
  return 1
}
# The checkout at a directory: _GHE is the workspace folder it belongs to and _GHR its repo's name (both empty when none). Read once
# per guard call, so no reach repeats the sourcing of workspace.sh or the git lookup.
_guard_ro_here() { # <dir> -> _GHE, _GHR
  local key="here"$'\x1f'"$1" lib="${BASH_SOURCE[0]%/*}" v
  if [ -z "${_GRO_MEMO[$key]+x}" ]; then
    v="$( exec 2>/dev/null
      . "$lib/workspace.sh" || exit 1
      h="$(ws_of_checkout "$1" 2>/dev/null)" || h=""
      common="$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" && r="$(basename "$(dirname "$common")")" || r=""
      printf '%s\x1f%s' "$h" "$r" )"
    _GRO_MEMO[$key]="$v"
  fi
  _GHE="${_GRO_MEMO[$key]%%$'\x1f'*}"; _GHR="${_GRO_MEMO[$key]#*$'\x1f'}"
}
# A workspace's read-only rows (name, tab, url, a line each): _GRW is "ok" and the rows, or "bad" when its workspace.yaml cannot be read.
_guard_ro_rows_of() { # <workspace folder> -> _GRW
  local key="rows"$'\x1f'"$1" rows lib="${BASH_SOURCE[0]%/*}"
  if [ -z "${_GRO_MEMO[$key]+x}" ]; then
    if rows="$( exec 2>/dev/null; . "$lib/workspace.sh" || exit 1; _guard_ro_rows "$1" )"; then _GRO_MEMO[$key]="ok"$'\x1f'"$rows"; else _GRO_MEMO[$key]="bad"; fi
  fi
  _GRW="${_GRO_MEMO[$key]}"
}
# The read-only repos of a workspace folder, one a line: name, tab, url. Fails when its workspace.yaml cannot be read.
_guard_ro_rows() { # <workspace folder>
  _yqr -r '.repos // [] | .[] | select(has("read_only") and .read_only != false) | [.name, (.url // "")] | @tsv' "$1/workspace.yaml"
}
_GUARD_RUNS_DENY='deny a run'"'"'s record (<ws>/.cel/runs/) is append-only and written only through cel, never by hand - read it with cel pipeline run show|list'
_guard_runs_target() { _guard_ws_cel_target runs "$@"; }
_guard_runs_write() { # <command> -> 0 when a piece writes to the runs folder
  [[ "$1" == *runs* || "$1" == *'*'* || "$1" == *'?'* || "$1" == *'['* ]] || return 1
  _guard_shell_writes_to _guard_runs_target "$1"
}

# THE BOX'S SHARED AGENTS ARE THE OWNER'S (docs/shared-agents.md).
# ${XDG_DATA_HOME:-~/.local/share}/cel/shared/ holds agents.yaml, the agents
# any product's pipeline may name as a step's owner (shared:<name>), so no
# agent declares one or changes what one is: every role's edit tools and a
# shell command that writes there are refused, as for a product's pipeline -
# the folder spelt out, from a variable ($XDG_DATA_HOME/cel/shared/...), by
# a glob, or from inside it. Reading it and `cel shared validate` stay open
# to everyone; the owner edits it himself. Best-effort, like every
# same-user rule here.
_guard_shared_dir() { printf ${1:+-v "$1"} '%s/cel/shared' "${XDG_DATA_HOME:-$HOME/.local/share}"; }
_guard_shared_path() { # <absolute path> -> 0 when it is the shared agents folder or in it
  local d; _guard_shared_dir d
  [ "$1" = "$d" ] || [[ "$1" == "$d"/* ]]
}
_GUARD_SHARED_DENY='deny the box'"'"'s shared agents (~/.local/share/cel/shared/) are the owner'"'"'s to declare, by hand - read them, and check them with cel shared validate'
# A LINE NAMING THE DATA HOME - $XDG_DATA_HOME or .local/share, however it is
# spelt and wherever on the line - may give any word that value
# (`D=$HOME/.local/share; ... $D/cel/shared`, `${XDG_DATA_HOME:-x}/cel/...`),
# so on such a line any word through a cel/shared folder is the box's
# folder, as the other host-only folders' rules read a line. A line naming
# neither - a repo's own cel/shared/ - is judged by where its words point.
_GUARD_DATA_HOME_RE='XDG_DATA_HOME|\.local/share'
_GUARD_CEL_SHARED_RE='(^|/)cel/shared(/|$)'
_guard_shared_target() { # <word> <dirs, tab-separated> -> 0 when the word reaches the folder
  local w="$1" d head last s
  local -a ds
  [ -z "${_GSW_DATA:-}" ] || [[ ! "$w" =~ $_GUARD_CEL_SHARED_RE ]] || return 0
  IFS=$'\t' read -r -a ds <<< "$2"
  _guard_shared_dir s
  for d in "${ds[@]}"; do
    if [[ "$w" == *[\*\?\[]* ]]; then
      # a glob: its folder resolved, its last component matched against the folder's
      head="${w%/*}" last="${w##*/}"
      [[ "$w" == */* ]] || head=.
      [[ "$head" != *[\*\?\[\$\`]* ]] || continue
      _guard_norm "$d" "$head" || continue
      _guard_shared_path "$_GN" && return 0
      # shellcheck disable=SC2053 # the component is a pattern on purpose
      [ "$_GN/shared" = "$s" ] && [[ shared == $last ]] && return 0
      continue
    fi
    _guard_norm "$d" "$w" || continue
    _guard_shared_path "$_GN" && return 0
    _guard_shared_path "$(_guard_resolve "$_GN")" && return 0
  done
  return 1
}
_guard_shared_write() { # <command> -> 0 when a piece writes to the shared agents folder
  [[ "$1" == *shared* || "$1" == *'*'* || "$1" == *'?'* || "$1" == *'['* ]] || return 1
  local _GSW_DATA=""
  [[ ! "$1" =~ $_GUARD_DATA_HOME_RE ]] || _GSW_DATA=1
  _guard_shell_writes_to _guard_shared_target "$1"
}

# A SHARED AGENT'S JOB KEEPS TO ITS OWN PRODUCT AND ITS OWN JOB
# (docs/shared-agents.md "A job's session"). A job's session -
# CEL_SHARED_AGENT=<name> at its launch - serves one product's PR, and
# every product's folder of the agent sits side by side:
# <ws>/.cel/shared/<name>/<product>/ (its memory file, its record, its jobs'
# folders), in every workspace on the box. What is its own is what its
# launch names - CEL_WORKSPACE, CEL_SHARED_AGENT and the checkout
# CEL_REVIEW_CHECKOUT names, <ws>/.cel/shared/<name>/<product>/<seq>/job/
# review: the product's MEMORY.md, and its own job's folder (<seq>/job).
# Every read tool, edit tool, search and shell line that reaches any other
# path in a .cel/shared/ folder - an earlier job's folder of the same
# product (another PR's checkout, pi memory and brief), the product's
# record, another product's, the agent's folder above its products - or the
# box's shared folder is refused: spelt out, relative, by a glob that
# matches there, built from pieces the line gives, or by a recursive read,
# search, copy or pack (_guard_tree_kind) from a folder above one. A launch
# that does not name its own job so has none: every .cel/shared/ path is
# refused. A search tool from above a workspace beside its own is refused
# unless its patterns keep out. Best-effort, like every same-user rule here:
# a path a program builds, or a workspace elsewhere walked into from above
# by a program of its own, is not seen.
_GUARD_SHARED_JOB_DENY='deny a shared agent'"'"'s job reads and writes only its product'"'"'s memory file and its own job'"'"'s folder under .cel/shared/ - an earlier job'"'"'s folder, the product'"'"'s record, another product'"'"'s, the agent'"'"'s folder above them and the box'"'"'s shared agents folder are not its to read, nor walked into from above'
_guard_shared_job_own() { # -> 1 when this is no shared agent's job; else 0, _GSJ_MEM (its memory file) and _GSJ_JOB (its job's folder), as spelt and resolved (none when its launch does not say)
  _GSJ_MEM=(); _GSJ_JOB=()
  local name="${CEL_SHARED_AGENT:-}" ws="${CEL_WORKSPACE:-}" co="${CEL_REVIEW_CHECKOUT:-}" rest p j r
  [ -n "$name" ] || return 1
  [[ "$name" =~ ^[a-z0-9][a-z0-9_-]*$ ]] && [[ "$ws" == /* ]] || return 0
  rest="${co#"$ws/.cel/shared/$name/"}"
  [ "$rest" != "$co" ] && [[ "$rest" =~ ^([A-Za-z0-9][A-Za-z0-9._-]*)/([1-9][0-9]*)/job/review$ ]] || return 0
  p="$ws/.cel/shared/$name/${BASH_REMATCH[1]}"; j="$p/${BASH_REMATCH[2]}/job"
  _GSJ_MEM=("$p/MEMORY.md"); _GSJ_JOB=("$j")
  r="$(_guard_resolve "$p/MEMORY.md" "$j")" || return 0
  [ "${r%%$'\n'*}" = "$p/MEMORY.md" ] || _GSJ_MEM+=("${r%%$'\n'*}")
  [ "${r#*$'\n'}" = "$j" ] || _GSJ_JOB+=("${r#*$'\n'}")
  return 0
}
_guard_shared_job_mine() { # <absolute path> -> 0 when it is the job's memory file, or its job's folder or in it
  local o
  for o in "${_GSJ_MEM[@]}"; do [ "$1" != "$o" ] || return 0; done
  for o in "${_GSJ_JOB[@]}"; do
    if [ "$1" = "$o" ] || [[ "$1" == "$o"/* ]]; then return 0; fi
  done
  return 1
}
_guard_shared_job_path() { # <absolute path> -> 0 when the job may not reach it
  _guard_shared_path "$1" && return 0
  case "$1/" in */.cel/shared/*) ;; *) return 1 ;; esac
  ! _guard_shared_job_mine "$1"
}
_guard_shared_job_test() { # <command> -> 0 when it reaches a path the job may not, read as written
  [[ "$1" =~ $_GUARD_DATA_HOME_RE && "$1" =~ (^|[^A-Za-z0-9_.-])cel/shared([^A-Za-z0-9_.-]|$) ]] && return 0
  _guard_cmd_reaches _guard_shared_job_path "$1" && return 0
  _guard_shared_job_words "$1" && return 0
  _guard_shared_job_trees "$1"
}
_guard_shared_job_reaches() { # <command> <the commands it runs> -> 0 when it reaches a path the job may not
  _guard_shared_job_own || return 1
  _guard_folder _guard_shared_job_test _guard_none "$1" "$2"
}
# A command that reads, searches, copies or packs a whole tree
# (_guard_tree_kind) given a folder above a .cel/shared/ folder - its own
# workspace's, one beside it, the box's (_guard_shared_job_stores) - or one
# in it that is not its own job's, or with no folder of its own run from
# such a folder, walks into another job's or product's; one given a folder
# the line gives no value for (`grep -r x $CEL_WORKSPACE`) may. A search's
# first plain word is what it looks for, not a folder.
_guard_shared_job_trees() { # <command> -> 0 when one walks where the job may not
  local i j n w d r v pati
  local -a words ds roots
  local -; set -f
  _guard_shared_job_stores
  _guard_walk "$1"
  for i in "${!_GW_SEG[@]}"; do
    IFS=$'\t' read -r -a ds <<< "${_GW_DIRS[i]}"
    # shellcheck disable=SC2206 # word splitting is the point; globbing is off
    words=(${_GW_SEG[i]})
    n=${#words[@]}
    [ "$n" -gt 0 ] && _guard_tree_kind "${words[@]}" || continue
    pati=-1
    if [ "$_GTK" = search ]; then
      for ((j = 1; j < n; j++)); do
        case "${words[j]}" in --regexp*|--file|--file=*|--files*|-*[ef]) break ;; -*) ;; *) pati=$j; break ;; esac
      done
    fi
    roots=()
    for ((j = 1; j < n; j++)); do
      [ "$j" != "$pati" ] || continue
      w="${words[j]}"; [[ "$w" != -* ]] || continue
      w="${w#*=}"; w="${w//[\\\'\"]/}"; [ -n "$w" ] || continue
      _guard_home_word "$w"; w="$_GHW"
      [[ "$w" != *'$'* && "$w" != *'`'* && "$w" != *$'\001'* ]] || return 0
      if [[ "$w" == *[*?[]* ]]; then w="${w%%[*?[]*}"; w="${w%/*}"; fi
      roots+=("${w:-.}")
    done
    _guard_tree_names_root "${words[@]}" || roots+=(.)
    for w in "${roots[@]}"; do
      for d in "${ds[@]}"; do
        _guard_norm "$d" "$w" || continue
        for r in "$_GN" "$(_guard_resolve "$_GN")"; do
          ! _guard_shared_job_mine "$r" || continue
          for v in "${_GSJ_S[@]}"; do
            ! _guard_search_reaches "$r" "" all "$v" 0 || return 0
          done
        done
      done
    done
  done
  return 1
}
# The words _guard_cmd_reaches cannot place: a glob is judged by every match
# on disk (any one in a folder the job may not reach refuses the line; more
# than the guard's bound refuses it too, as nothing past the bound is seen),
# and a word naming .cel/shared/ with a part the line gives no value for
# (`$X/.cel/shared/...`) is refused - it could be any product's.
_guard_shared_job_words() { # <command> -> 0 when one reaches a path the job may not
  local i w d m to=/usr/bin/timeout
  local -a t ds ms
  local -; set -f
  [ -x "$to" ] || to=timeout
  _guard_walk "$1"
  for i in "${!_GW_SEG[@]}"; do
    IFS=$'\t' read -r -a ds <<< "${_GW_DIRS[i]}"
    # shellcheck disable=SC2206 # word splitting is the point; globbing is off
    t=(${_GW_SEG[i]})
    for w in "${t[@]}"; do
      w="${w#*=}"; w="${w##*[<>]}"; w="${w//[\\\'\"]/}"
      [ -n "$w" ] && [[ "$w" != -* ]] || continue
      _guard_home_word "$w"; w="$_GHW"
      if [[ "$w" == *'$'* || "$w" == *'`'* || "$w" == *$'\001'* ]]; then
        [[ "$w" == *.cel/shared* ]] && return 0
        continue
      fi
      [[ "$w" == *[*?[]* ]] || continue
      for d in "${ds[@]}"; do
        case "$w" in /*) m="$w" ;; *) [ -n "$d" ] && [ "$d" != '?' ] || continue; m="$d/$w" ;; esac
        mapfile -t ms < <("$to" "$_GUARD_GLOB_SECS" /bin/bash -O extglob -O nullglob -c '
          IFS=; m=($1)
          [ "${#m[@]}" -le "$2" ] || { echo /; exit 0; }
          [ "${#m[@]}" -eq 0 ] || { printf "%s\n" "${m[@]}"; realpath -m -- "${m[@]}" 2>/dev/null; }' _ "$m" "$_GUARD_GLOB_CAP" 2>/dev/null; printf '\n')
        for m in "${ms[@]}"; do
          [ -n "$m" ] || continue
          [ "$m" != / ] || return 0
          _guard_norm / "$m" && _guard_shared_job_path "$_GN" && return 0
        done
      done
    done
  done
  return 1
}
# The folders a shared job's search may not walk into from above: every
# workspace's .cel/shared beside its own (a part `*` is any name), as spelt
# and resolved, and the box's shared folder.
_guard_shared_job_stores() { # -> _GSJ_S
  local up="${CEL_WORKSPACE%/*}" r
  _GSJ_S=("${up:-/}/*/.cel/shared" "$(_guard_shared_dir)")
  r="$(_guard_resolve "${up:-/}")" && [ "$r" = "${up:-/}" ] || _GSJ_S+=("${r%/}/*/.cel/shared")
}

# ANOTHER PROCESS'S ENVIRONMENT AND ARGV ARE NOT AN AGENT'S TO READ: a
# service's environ or command line can carry what it was started with (a
# token, a key). Any line naming /proc together with environ or cmdline is
# refused, and so is a read tool on /proc/<pid>/environ|cmdline. Best-effort,
# like every same-user rule here.
_guard_reads_proc_env() { # <command> -> 0 when it does
  [[ "$1" == */proc* ]] && [[ "$1" =~ (environ|cmdline) ]]
}
_guard_proc_env_path() { # <path> -> 0 when it is a process's environ or cmdline
  local p="$1"
  _guard_norm "${_GUARD_CWD:-$PWD}" "$1" && p="$_GN"
  [[ "$p" =~ ^/proc/[^/]+(/task/[^/]+)?/(environ|cmdline)$ ]]
}
_GUARD_PROC_ENV_DENY='deny another process'"'"'s environment and command line (/proc/<pid>/environ, cmdline) are not an agent'"'"'s to read - ps and cel fleet show what runs'

# PATHS ARE COMPARED RESOLVED. _guard_norm makes a word absolute against a
# base and folds `.`, `..` and `//` without touching the disk, into _GN. A word
# whose value is not in the text - a variable, a glob (an extended one's
# group included, _guard_extglob_protect), ~user, a substitution - has none:
# rc 1, and callers that need it refuse. _guard_resolve then follows
# existing symlinks (realpath -m), every path in one call.
_guard_norm() { # <base> <word> -> 0 and _GN, or 1
  local base="$1" w="$2" p part
  local -a out=()
  _GN=""
  case "$w" in ''|*'$'*|*'`'*|*'*'*|*'?'*|*'['*|*'{'*|*$'\005'*) return 1 ;; esac
  case "$w" in '~') w="$HOME" ;; '~/'*) w="$HOME/${w#'~/'}" ;; '~'*) return 1 ;; esac
  case "$w" in
    /*) p="$w" ;;
    *) [ -n "$base" ] && [ "$base" != '?' ] || return 1; p="$base/$w" ;;
  esac
  local IFS=/
  for part in $p; do
    case "$part" in
      ''|.) ;;
      ..) [ "${#out[@]}" -eq 0 ] || out=("${out[@]:0:${#out[@]}-1}") ;;
      *) out+=("$part") ;;
    esac
  done
  _GN="/${out[*]}"
}
_guard_resolve() { # <absolute path...> -> each with symlinks followed, one per line
  [ $# -gt 0 ] || return 0
  realpath -m -- "$@" 2>/dev/null || printf '%s\n' "$@"
}

# AN EXTENDED GLOB IS ONE WORD. `@(sh)`, `+(sh)`, `?(x)sh`, `*(s)`, `!(x)`
# are patterns once `shopt -s extglob` (or `bash -O extglob`) is on, but the
# readers below split a line at `(`, `)` and `|`. A group - an operator, `(`,
# a pattern list with no space, quote, backslash, `;`, `&`, `<` or `>` in it,
# `)` - has its `(`, `)` and `|` written \005 \006 \007, innermost first, so
# the word reaches the glob rules whole; _guard_extglob_word puts them back.
# A group with any of those is left as it is (_guard_extglob_unread).
_guard_extglob_protect() { # <text> -> _GXP
  local s="$1" g re='^(.*[@?*+!])\(([^()[:space:];&<>\\'"'"'"]*)\)(.*)$'
  while [[ "$s" =~ $re ]]; do
    g="${BASH_REMATCH[2]//|/$'\007'}"
    s="${BASH_REMATCH[1]}"$'\005'"$g"$'\006'"${BASH_REMATCH[3]}"
  done
  _GXP="$s"
}
_guard_extglob_word() { # <protected word> -> _GXW: it as bash reads it
  _GXW="${1//$'\005'/(}"; _GXW="${_GXW//$'\006'/)}"; _GXW="${_GXW//$'\007'/|}"
}

# EVERY COMMAND IN THE LINE WITH THE DIRECTORIES IT MAY RUN IN: the pane's
# (_GUARD_CWD) and every directory a cd/pushd before it named - from each
# earlier candidate, and the earlier ones kept, since a subshell's cd may have
# ended. `?` is a directory that cannot be told (cd -, cd $X). File-descriptor
# duplications (2>&1, &>) are folded first so their `&` does not split a
# command, and an extended glob's group is kept in its word. Sets _GW_SEG[i]
# and _GW_DIRS[i] (tab-separated).
# Memoised per guard call and launch directory: the segments and their directories are kept as shell text (%q), so a repeat
# restores them with no process.
_guard_walk() { # <command> -> _GW_SEG, _GW_DIRS
  local key="walk"$'\x1f'"${_GUARD_CWD:-$PWD}"$'\x1f'"$1" s d
  if [ -z "${_GRO_MEMO[$key]+x}" ]; then
    _guard_walk_now "$1"
    s=""; d=""
    if [ "${#_GW_SEG[@]}" -gt 0 ]; then printf -v s '%q ' "${_GW_SEG[@]}"; fi
    if [ "${#_GW_DIRS[@]}" -gt 0 ]; then printf -v d '%q ' "${_GW_DIRS[@]}"; fi
    _GRO_MEMO[$key]="$s"$'\x1f'"$d"
  fi
  s="${_GRO_MEMO[$key]%%$'\x1f'*}"; d="${_GRO_MEMO[$key]#*$'\x1f'}"
  eval "_GW_SEG=($s)"; eval "_GW_DIRS=($d)"
}
_guard_walk_now() { # <command> -> _GW_SEG, _GW_DIRS (see _guard_walk)
  local seg w d joined="${_GUARD_CWD:-$PWD}"
  local -a dirs=("${_GUARD_CWD:-$PWD}") t nds
  _GW_SEG=(); _GW_DIRS=()
  while IFS= read -r seg || [ -n "$seg" ]; do
    [ -n "$seg" ] || continue
    _GW_SEG+=("$seg")
    _GW_DIRS+=("$joined")
    case "$seg" in
      cd|"cd "*|pushd|"pushd "*|popd|"popd "*)
        read -r -a t <<< "$seg"
        w="${t[1]:-~}"; case "$w" in -[LPe@]) w="${t[2]:-~}" ;; esac
        [ "${t[0]}" != popd ] || w=-
        nds=()
        for d in "${dirs[@]}"; do
          if [ "$w" != - ] && _guard_norm "$d" "$w"; then nds+=("$_GN"); else nds+=('?'); fi
        done
        dirs+=("${nds[@]}")
        printf -v joined '%s\t' "${dirs[@]}"; joined="${joined%$'\t'}" ;;
    esac
  done < <(_guard_extglob_protect "$1"; _guard_segments "$(printf '%s' "$_GXP" | sed -E 's/[0-9]*>&[0-9-]+/ /g; s/\|&/|/g; s/&>/>/g')")
}

# Does any word of the command, resolved, name a launch directory?
_guard_cmd_reaches_launch() { # <command> -> 0 when it does
  _guard_names_launch_token "$1" && return 0
  _guard_cmd_reaches _guard_launch_path "$1"
}
# ... or the sandbox state folder?
_guard_cmd_reaches_sandbox() { # <command> -> 0 when it does
  _guard_names_sandbox_state "$1" && return 0
  _guard_cmd_reaches _guard_sandbox_path "$1" && return 0
  _guard_glob_reaches "$(_guard_sandbox_dir)" "$1"
}
# ... or the decide bridge's folder? The line's name, its words and its glob, then where each word points (_guard_store_reached),
# read from the commands it runs (the second argument). _guard_folder judges the line spelt out, and with each substitution's path.
# _GSR_WHY says which refusal fits.
_guard_cmd_reaches_bridge() { # <command> [the commands it runs: _guard_lines] -> 0 when it does
  local d; d="$(_guard_bridge_dir)"
  _GSR_WHY=in
  _guard_names_bridge_state "$1" && return 0
  _guard_cmd_reaches _guard_bridge_path "$1" && return 0
  _guard_glob_reaches "$d" "$1" && return 0
  # a glob under the store reached through $HOME is seen only once the line is spelt (the shared retry does not try globs)
  _guard_spell "${2-$1}"
  _guard_store_reached "$d" "$1" "$_GSP"
}
# A glob that reaches the bridge's folder, as written or spelt out (_GSR_WHY=glob).
_guard_bridge_glob() { # <the line as written> <its commands> -> 0 when one does
  local d; d="$(_guard_bridge_dir)"
  _GSR_WHY=glob
  _guard_glob_reaches "$d" "$1" && return 0
  _guard_spell "$2"
  [ "$_GSP" != "$2" ] && _guard_glob_reaches "$d" "$_GSP"
}
# A GLOB HAS NO VALUE IN THE TEXT, so _guard_norm skips it: `cd
# ~/.local/share/cel && cat s*/keys/*` names the key files all the same. A
# word with a wildcard reaches a host-only folder when its plain head
# (resolved) is the folder or above it, and each wildcard component below
# that head matches the folder's path component for component - so `*.txt`
# in the home folder does not, and `s*/keys/*` beside the folder does. An
# extended glob's group is a wildcard too, read as bash reads it.
_guard_glob_prefix() { # <word> -> _GGP: its plain text before the first wildcard or extended group
  local x=$'\005' a b
  a="${1%%[*?[]*}"; b="${1%%[@?*+!]"$x"*}"
  [ "${#b}" -ge "${#a}" ] || a="$b"
  _GGP="$a"
}
# A word that starts with the home - `~`, `$HOME`, `${HOME}`, quoted or not -
# has that start spelt out, so a glob written from the home is judged as one
# written with the path; any other `$` stays, and the word stays unknown.
_guard_home_word() { # <word> -> _GHW
  local w="$1" r
  case "$w" in '"$HOME"'*|'"${HOME}"'*) w="${w#\"}"; r="${w#*\"}"; w="${w%%\"*}$r" ;; esac
  case "$w" in
    '~'|'~/'*) w="$HOME${w#'~'}" ;;
    '$HOME'|'$HOME/'*) w="$HOME${w#'$HOME'}" ;;
    '${HOME}'|'${HOME}/'*) w="$HOME${w#'${HOME}'}" ;;
  esac
  _GHW="$w"
}
_guard_ext_match() { # <string> <pattern> -> 0 when it matches, extended globs read
  local r=1
  # shellcheck disable=SC2053 # the pattern is a pattern on purpose
  if shopt -q extglob; then [[ $1 == $2 ]]; return; fi
  shopt -s extglob
  # shellcheck disable=SC2053
  [[ $1 == $2 ]] && r=0
  shopt -u extglob; return "$r"
}
_guard_glob_reaches() { # <folder> <command> -> 0 when a glob word does
  local sb i w d p head rest pat part k
  local -a t ds pats parts
  local -; set -f
  sb="$1"
  _guard_walk "$2"
  for i in "${!_GW_SEG[@]}"; do
    if [[ "${_GW_DIRS[i]}" == *$'\t'* ]]; then IFS=$'\t' read -r -a ds <<< "${_GW_DIRS[i]}"; else ds=("${_GW_DIRS[i]}"); fi
    # shellcheck disable=SC2206 # word splitting is the point; globbing is off
    t=(${_GW_SEG[i]})
    for w in "${t[@]}"; do
      w="${w#*=}"; w="${w##*[<>]}"
      case "$w" in *'*'*|*'?'*|*'['*|*$'\005'*) ;; *) continue ;; esac
      case "$w" in *'$'*|*'`'*) continue ;; esac
      # the plain head (components before the first wildcard) and the rest
      _guard_glob_prefix "$w"; p="$_GGP"
      head="${p%/*}"; [[ "$p" == */* ]] || head=""
      _guard_extglob_word "${w#"$head"}"; pat="${_GXW#/}"
      [ -n "$head" ] || { case "$w" in /*) head=/ ;; *) head=. ;; esac; }
      for d in "${ds[@]}"; do
        _guard_norm "$d" "$head" || continue
        case "$sb/" in "$_GN"/*|"${_GN%/}"/*) ;; *) continue ;; esac
        rest="${sb#"${_GN%/}"}"; rest="${rest#/}"
        [ -n "$rest" ] || return 0
        IFS=/ read -r -a pats <<< "$pat"
        IFS=/ read -r -a parts <<< "$rest"
        for k in "${!pats[@]}"; do
          [ "$k" -lt "${#parts[@]}" ] || return 0
          part="${parts[k]}"
          _guard_ext_match "$part" "${pats[k]}" || continue 2
        done
        return 0
      done
    done
  done
  return 1
}
# What a glob word matches on disk that resolves elsewhere: a link named for
# something harmless (tests/decide-bridge.test.sh -> the bridge's folder) is
# reached by `tests/decide-bridge.test.s?`, a `*`, a `[...]` or an extended
# group (`@(sh)`) as by its name. A child bash lists the matches against the
# folder the word's command runs in, extended globs on, and resolves them in
# one call; a match that is already its own resolved path is left to the
# store's own glob rule (_guard_glob_reaches, which reads the glob against
# the store's path). It is BOUNDED: more than _GUARD_GLOB_CAP matches, or
# over _GUARD_GLOB_SECS seconds, and nothing is known of them - _GGB=1, and
# _guard_glob_local says whether that refuses. Once per line: guard_classify
# empties the cache (_GUARD_GM) and every store's rule shares it. The home at
# its start is spelt out (_guard_home_word); a word with any other part the
# line gives no value for ($, `) or one under ~user is not expanded.
_GUARD_GLOB_CAP=2000 _GUARD_GLOB_SECS=1
declare -gA _GUARD_GM=()
declare -gA _GRO_MEMO=()   # the read-only judgements of one guard_classify call, by key (see _guard_read_only_write)
declare -g _GRO_NEST_CAP=4   # the most substitutions a line may nest with a write in it and still be judged (see _guard_ro_in_subst_now)
_guard_glob_matches() { # <folder> <glob word> -> _GGM: each match's resolved path that differs; _GGB
  local w k="$1"$'\t'"$2" out to=/usr/bin/timeout
  _GGM=(); _GGB=0
  [ -n "$1" ] && [ "$1" != '?' ] || return 0
  _guard_home_word "$2"
  case "$_GHW" in *'$'*|*'`'*|'~'[!/]*) return 0 ;; esac
  if [ -z "${_GUARD_GM[$k]+x}" ]; then
    _guard_extglob_word "$_GHW"; w="${_GXW//[\\\'\"]/}"
    case "$w" in /*) ;; *) w="${1%/}/$w" ;; esac
    [ -x "$to" ] || to=timeout
    # shellcheck disable=SC2016 # the child's own script
    out="$("$to" "$_GUARD_GLOB_SECS" /bin/bash -O extglob -O nullglob -c '
      IFS=; m=($1)
      [ "${#m[@]}" -le "$2" ] || { echo B; exit 0; }
      [ "${#m[@]}" -gt 0 ] || exit 0
      mapfile -t r < <(realpath -m -- "${m[@]}" 2>/dev/null)
      for i in "${!r[@]}"; do [ "${r[i]}" = "${m[i]}" ] || printf "M%s\n" "${r[i]}"; done
    ' _ "$w" "$_GUARD_GLOB_CAP" 2>/dev/null)" || out=B
    _GUARD_GM[$k]="$out"
  fi
  out="${_GUARD_GM[$k]}"
  case "$out" in B*) _GGB=1; return 0 ;; '') return 0 ;; esac
  mapfile -t _GGM <<< "$out"; _GGM=("${_GGM[@]#M}")
}
# A GLOB PAST THE BOUND is refused only where a link to a host-only folder
# could be among its matches: its plain start in the home, the cel data or
# state folder, or a checkout (a folder holding .git, or one under it).
# Elsewhere - /usr, /tmp, / - it runs, as an unexpanded glob always did.
_guard_glob_local() { # <folder> <glob word> -> 0 when it is there
  local a h p
  _guard_home_word "$2"; _guard_glob_prefix "$_GHW"; p="${_GGP//[\\\'\"]/}"
  case "$p" in */*) p="${p%/*}"; [ -n "$p" ] || p=/ ;; *) p=. ;; esac
  _guard_norm "$1" "$p" || return 0
  a="$_GN"
  for h in "$HOME" "${XDG_DATA_HOME:-$HOME/.local/share}/cel" "${XDG_STATE_HOME:-$HOME/.local/state}/cel"; do
    h="${h%/}"; { [ "$a" = "$h" ] || [[ "$a" == "$h"/* ]]; } && return 0
  done
  while :; do
    [ -e "$a/.git" ] && return 0
    [ "$a" != / ] || return 1
    a="${a%/*}"; [ -n "$a" ] || a=/
  done
}
_GUARD_GLOB_BOUND_DENY="deny this glob matches more than $_GUARD_GLOB_CAP files, or takes over ${_GUARD_GLOB_SECS}s to list, in your home, the cel data or state folder or a checkout - where a link to a host-only folder (the decide bridge's token, a launch token, the sandbox keys) could be among them and the guard cannot check them all; narrow it (name the folder, or fewer wildcards). (The guard judges shell commands only: a tripwire, not a wall.)"
# AN EXTENDED GLOB GROUP THE GUARD CANNOT KEEP WHOLE - a space, a quote, a
# backslash, `;`, `&`, `<` or `>` inside it (`@("a b"|x)`, `a@( )b`) - is
# read by bash as one word and by the guard as pieces. No attempt is made to
# read its quoting: the line is refused when the text before such a group
# starts where a link to a host-only folder could live (_guard_glob_local,
# against every folder the line runs in); elsewhere it runs. A quoted pattern's
# bracket opens no group (_guard_quoted_groups).
_guard_extglob_unread() { # <text, groups kept whole by _guard_extglob_protect> -> 0 when one starts there
  local s="$1" re='([^[:space:];&|<>]*)[@?*+!]\(' p d i
  local -a ds
  local -A dirs=()
  [[ "$s" =~ $re ]] || return 1
  if [[ "$s" == *[\'\"]* ]]; then
    _guard_quoted_groups "$s"
    [[ "$_GQG" =~ $re ]] || return 1
  else _GQG="$s"; fi
  _guard_walk "$s"
  s="$_GQG"
  for i in "${!_GW_DIRS[@]}"; do
    IFS=$'\t' read -r -a ds <<< "${_GW_DIRS[i]}"
    for d in "${ds[@]}"; do dirs[$d]=1; done
  done
  while [[ "$s" =~ $re ]]; do
    p="${BASH_REMATCH[1]}"; s="${s#*"${BASH_REMATCH[0]}"}"
    for d in "${!dirs[@]}"; do _guard_glob_local "$d" "$p*" && return 0; done
  done
  return 1
}
_GUARD_EXTGLOB_UNREAD_DENY="deny an extended glob group with a space, quote, backslash or one of ; & < > inside it is read by bash as one word and by the guard as pieces, and this one starts in your home, the cel data or state folder or a checkout, where a link to a host-only folder could be among its matches - write the group without them (\`?\` for a space, one name per alternative). (The guard judges shell commands only: a tripwire, not a wall.)"
_guard_none() { return 1; }
# Does any word of the command, resolved against the directories it may run
# in, satisfy <predicate> (a function of one absolute path)? A glob word is
# judged by each match on disk that resolves elsewhere (_guard_glob_matches);
# one past the bound where a link could hide (_guard_glob_local) counts as
# reaching, and sets _GUARD_GLOB_PAST=1 so the refusal can say why.
_guard_cmd_reaches() { # <predicate> <command> -> 0 when one does
  local pred="$1"; shift
  local i w c d r k
  local -a t ds cands abs=() gabs=()
  local -A seen=()
  local -; set -f   # split words below without globbing them
  _guard_walk "$1"
  for i in "${!_GW_SEG[@]}"; do
    if [[ "${_GW_DIRS[i]}" == *$'\t'* ]]; then IFS=$'\t' read -r -a ds <<< "${_GW_DIRS[i]}"; else ds=("${_GW_DIRS[i]}"); fi
    # shellcheck disable=SC2206 # word splitting is the point; globbing is off
    t=(${_GW_SEG[i]})
    for w in "${t[@]}"; do
      cands=("$w")
      [[ "$w" != *=* ]] || cands+=("${w#*=}")
      [[ "$w" != *[\<\>]* ]] || cands+=("${w##*[<>]}")
      for c in "${cands[@]}"; do
        [ -n "$c" ] && [[ "$c" != -* ]] || continue
        for d in "${ds[@]}"; do
          k="$d"$'\t'"$c"; [ -z "${seen[$k]+x}" ] || continue; seen[$k]=1
          if [[ "$c" == *[*?[]* || "$c" == *$'\005'* ]]; then
            _guard_glob_matches "$d" "$c"; gabs+=("${_GGM[@]}")
            [ "$_GGB" = 0 ] || ! _guard_glob_local "$d" "$c" || { _GUARD_GLOB_PAST=1; return 0; }
          else _guard_norm "$d" "$c" && abs+=("$_GN"); fi
        done
      done
    done
  done
  # a glob's matches come resolved already: each is checked once
  for r in "${gabs[@]}"; do "$pred" "$r" && return 0; done
  [ "${#abs[@]}" -gt 0 ] || return 1
  for r in "${abs[@]}"; do "$pred" "$r" && return 0; done
  while IFS= read -r r; do "$pred" "$r" && return 0; done < <(_guard_resolve "${abs[@]}")
  return 1
}
_guard_path_reaches_launch() { # <file path> -> 0 when it is in a launch dir
  _guard_names_launch_token "$1" && return 0
  _guard_norm "${_GUARD_CWD:-$PWD}" "$1" || return 1
  _guard_launch_path "$_GN" || _guard_launch_path "$(_guard_resolve "$_GN")"
}
_guard_path_reaches() { # <predicate> <file path> -> 0 when the path, resolved, satisfies it
  _guard_norm "${_GUARD_CWD:-$PWD}" "$2" || return 1
  "$1" "$_GN" || "$1" "$(_guard_resolve "$_GN")"
}

# A HOST-ONLY STORE IS JUDGED BY WHERE A WORD POINTS, NOT HOW IT IS SPELT.
# The rules above read a line as written, so a folder name joined from
# pieces (`dec""ide`, `${d}-bridge`, `$HOME/.../*/token`), or a command that
# reads everything under a folder ABOVE the store (`grep -r x
# ~/.local/share/cel`), names nothing they look for. Two steps close that:
#
# 1. _guard_spell SPELLS THE LINE OUT, as far as the line itself says:
#    quotes and backslashes go, `$HOME`, `$XDG_DATA_HOME` and `$PWD` and
#    every name the line gives a value (NAME=value, `for NAME in ...`) are
#    put in - a name given several values as `{a,b}` - `${NAME:-word}` takes
#    its word, and `{a,b}` is spread out. What the line gives no value for -
#    any other `$NAME` or `${...}`, `$(...)`, a backquote, `$'\x..'`, `{}`,
#    `{1..3}`, a name `read` sets, xargs' -I mark - becomes one UNKNOWN mark
#    (_GUARD_U) in its word. The old rules then read the spelt line too.
# 2. _guard_store_reached RESOLVES EACH WORD against every folder its
#    command may run in (_guard_walk), `..` folded and symlinks followed
#    (the store's own path too), and refuses:
#    - a glob or unknown word that could be the store or a file in it: its
#      plain start is the store or above it, and each part after matches
#      the store's path part for part (as _guard_glob_reaches). A word with
#      an UNKNOWN part is judged only when its plain start is the store's
#      data home or under it (`.../cel/$x/token`): there it FAILS CLOSED.
#      Further up (`~/$x`, `/$a/d` in a sed script) nothing is known of it;
#    - a command that reads, copies or packs a WHOLE TREE (_guard_tree_kind)
#      given the store or any folder above it - the cel data folder, ~, / -
#      or, for a search, run in one and given none of its own (`cd
#      ~/.local/share/cel && rg x`). `find` counts when it runs a command
#      on what it finds or its output is handed on to anything but a
#      viewer; a copy's destination does not;
#    - a tree reader whose folder the line gives no value for (`grep -r x
#      $d`, `... | xargs grep -r x`) on a line that names the cel data
#      folder or its data home.
# A TRIPWIRE STILL (docs/background-services.md "What an agent could still
# do"): a path a program builds (python, awk, a script file), a variable or
# folder an EARLIER call set, a file of names read later, an agent's own
# search tool - nothing on the line says where those point.
_GUARD_U=$'$\001'
_guard_braces() { # <word> -> _GBR: it with each {a,b} spread out; {} and {1..3} are unknown
  local re='^(.*)\{([^{}]*)\}(.*)$' t pre body post
  local -a todo=("$1")
  _GBR=()
  while [ "${#todo[@]}" -gt 0 ]; do
    t="${todo[0]}"; todo=("${todo[@]:1}")
    [[ "$t" =~ $re ]] || { _GBR+=("$t"); continue; }
    pre="${BASH_REMATCH[1]}" body="${BASH_REMATCH[2]}" post="${BASH_REMATCH[3]}"
    if [[ "$body" != *,* ]] || [ $(( ${#todo[@]} + ${#_GBR[@]} )) -gt 64 ]; then
      todo+=("$pre$_GUARD_U$post"); continue
    fi
    body+=,
    while [ -n "$body" ]; do todo+=("$pre${body%%,*}$post"); body="${body#*,}"; done
  done
}
# Memoised per guard call: _GSP only, so a repeat sets it with no process.
_guard_spell() { # <command> -> _GSP: it with its words spelt out, as far as the line itself says
  local key="spell"$'\x1f'"$1"
  if [ -z "${_GRO_MEMO[$key]+x}" ]; then _guard_spell_now "$1"; _GRO_MEMO[$key]="$_GSP"; fi
  _GSP="${_GRO_MEMO[$key]}"
}
_guard_spell_now() { # <command> -> _GSP (see _guard_spell)
  local s="$1" dh="${XDG_DATA_HOME:-$HOME/.local/share}" H=$'\002' B=$'\003' FS=$'\034' nl=$'\n' IFS=$' \t\n'
  local re m n v w t out rest line op
  local -i bt pass
  local -A val=()
  _GSP="$s"
  case "$s" in *[\$\\\`{\'\"]*|*xargs*-I*) ;; *) return 0 ;; esac
  local -; set -f
  local HU="$H"$'\001'
  s="${s//\\$nl/}"
  # xargs -I <mark>: the mark stands for whatever xargs reads
  re='xargs[^|;&]*[[:space:]]-I[[:space:]]*([^[:space:]]+)'
  if [[ "$s" =~ $re ]]; then
    m=${BASH_REMATCH[1]//[\'\"]/}
    # (not ${s//"$m"/...}: a mark of % or # would anchor that pattern)
    [ -z "$m" ] || while [[ "$s" == *"$m"* ]]; do s="${s%%"$m"*}$HU${s#*"$m"}"; done
  fi
  # $'...': its text, or unknown when it holds an escape
  re='\$'"'"'([^'"'"']*)'"'"
  while [[ "$s" =~ $re ]]; do
    v="${BASH_REMATCH[1]}"; [[ "$v" != *\\* ]] || v="$HU"
    s="${s/"${BASH_REMATCH[0]}"/"$v"}"
  done
  # the values the line itself gives a name (\034 between several); a
  # value that is a command's output, a list, or added to (+=) is unknown
  re='(^|[[:space:];&|(`'"'"'"])([A-Za-z_][A-Za-z0-9_]*)(\+?)=([^[:space:];&|)]*)'
  rest="$s"
  while [[ "$rest" =~ $re ]]; do
    n="${BASH_REMATCH[2]}" v="${BASH_REMATCH[4]}"
    [ -z "${BASH_REMATCH[3]}" ] || v="$HU"
    rest="${rest#*"${BASH_REMATCH[0]}"}"
    case "$v" in *'$('*|*'`'*|'('*) v="$HU" ;; esac
    val[$n]="${val[$n]+${val[$n]}$FS}$v"
  done
  re='(^|[[:space:];&|(`'"'"'"])for[[:space:]]+([A-Za-z_][A-Za-z0-9_]*)[[:space:]]+in[[:space:]]+([^;&|)'"$nl"']*)'
  rest="$s"
  while [[ "$rest" =~ $re ]]; do
    n="${BASH_REMATCH[2]}" v="${BASH_REMATCH[3]}"
    rest="${rest#*"${BASH_REMATCH[0]}"}"
    case "$v" in *'$('*|*'`'*) v="$HU" ;; esac
    for w in $v; do val[$n]="${val[$n]+${val[$n]}$FS}$w"; done
  done
  # a name something else sets (read, mapfile, getopts, select, printf -v)
  re='(^|[[:space:];&|(`'"'"'"])(read|mapfile|readarray|getopts|select|printf)[[:space:]]+([^;&|)'"$nl"']*)'
  rest="$s"
  while [[ "$rest" =~ $re ]]; do
    v="${BASH_REMATCH[3]}"
    rest="${rest#*"${BASH_REMATCH[0]}"}"
    for w in $v; do [[ "$w" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] && [ -n "${val[$w]+x}" ] && val[$w]="$HU"; done
  done
  # every $... put in or marked unknown, innermost first; a value may hold
  # another name, so up to four rounds. Marks carry \002 for their `$`.
  re='^([^$`]*)(\$\{[A-Za-z_][A-Za-z0-9_]*(:?[-=][^{}$`]*)?\}|\$\{[^{}$`]*\}|\$\(\(|\$\(|\$[A-Za-z_][A-Za-z0-9_]*|\$[0-9@*#?!$-]|`|\$)(.*)$'
  for pass in 1 2 3 4; do
    out=""; rest="$s"; bt=0
    while [[ "$rest" =~ $re ]]; do
      out+="${BASH_REMATCH[1]}"; t="${BASH_REMATCH[2]}"; rest="${BASH_REMATCH[4]}"
      case "$t" in
        '$((') out+="$HU" ;;
        '$(') out+="$HU$H(" ;;
        '`') bt=$((1 - bt)); [ "$bt" = 0 ] || out+="$HU"; out+="$B" ;;
        '$') out+='$' ;;
        '${'*|'$'[A-Za-z_]*)
          n="${t#\$}"; n="${n#\{}"; n="${n%\}}"
          op="${n#"${n%%[!A-Za-z0-9_]*}"}"; n="${n%"$op"}"
          case "$op" in :[-=]*) op="${op:2}"; w=1 ;; [-=]*) op="${op:1}"; w=1 ;; '') w=1 ;; *) w=0 ;; esac
          case "$w$n" in
            0*|1) v="$HU" ;;
            1HOME) v="$HOME" ;;
            1XDG_DATA_HOME) v="$dh" ;;
            1PWD) v=. ;;
            1USER|1LOGNAME) v="${USER:-${LOGNAME:-$HU}}" ;;
            *)
              # no value on the line: unknown, or its default word too
              v="${val[$n]-}"
              if [ -z "$v" ]; then
                case "$op" in ''|*[{},]*) v="$HU" ;; *) v="{$HU,$op}" ;; esac
              elif [[ "$v" == *"$FS"* ]]; then
                case "$v" in *[{},]*) v="$HU" ;; *) v="{${v//"$FS"/,}}" ;; esac
              fi ;;
          esac
          out+="$v" ;;
        *) out+="$HU" ;;
      esac
    done
    out+="$rest"
    [ "$out" != "$s" ] || break
    s="$out"
  done
  s=${s//\$/$HU}; s=${s//$H/\$}; s=${s//$B/\`}
  s=${s//[\'\"]/}
  s=${s//\\\\/$B}; s=${s//\\/}; s=${s//$B/\\}
  if [[ "$s" == *'{'*'}'* ]]; then
    out=""
    while IFS= read -r line || [ -n "$line" ]; do
      for w in $line; do
        if [[ "$w" == *'{'*'}'* ]]; then _guard_braces "$w"; out+="${_GBR[*]} "; else out+="$w "; fi
      done
      out+="$nl"
    done <<< "$s"
    s="${out%"$nl"}"
  fi
  _GSP="$s"
}
# THE PROTECTED FOLDERS' ONE CHECK. Every rule that keeps an agent out of a protected folder - the launch tokens, the
# sandbox, the QA status, the decide bridge, the A2A and step-key folders, a shared agent's job, the box's shared agents, a
# workspace's checkpoint, pipelines, runs and products, workspace.local.yaml, ~/.hermes and the two token files - is judged by
# _guard_folder in the same way: the rule as written; then the rule again on the line with its variables and home spelt out
# (_guard_spell), so a write or read through a variable the line sets is the folder's; then, where the line has a command
# substitution (`$(...)`, backquotes), the rule again with each substitution replaced by the absolute path its own text names
# (_guard_subst_candidates). So `d=$(printf %s ~/x); ... "$d/y"` is judged as `~/x/y`, and a substitution that names no absolute
# path (`$(date +%s)`) is not refused for its value; a substitution whose text names the folder by its name is refused outright.
# THE LIMITS: a value a substitution builds from pieces, or names only by a relative path, and a name built from pieces, remain
# tripwires, as the rest of this guard is.
# THE SUBSTITUTION SCAN. _guard_subst_scan reads a command's text once, as bash reads it, and finds its substitutions: each
# $(...) that no other $(...) holds (a $((...)) is one too, its body the parenthesised expression), and each backquoted one,
# inside a $(...) as well. Quotes and backslashes decide what counts: a single-quoted text holds none ('...', and $'...' with
# its backslash escapes); a double-quoted text holds $(...)s and backquotes, and its parentheses count for nothing; a
# backslash escapes the next character; a # that starts a word is a comment to the end of its line; a backquote's body is
# its own text and ends at the next backquote that no backslash escapes. Each substitution is an entry: its kind (_GSE_K:
# $ for a $(...), b for a backquote), its span (_GSE_S from its first character, _GSE_E just past its last), its body
# (_GSE_BODY), the entry it lies in (_GSE_UP, -1 for none) and its number (_GSE_NUM): the $(...)s first, in the line's
# order, then the backquotes, in theirs. _GSB, _GSPUT and _guard_subst_put index substitutions by that number.
# _GSE_BQD is 1 when a backquote holds a $(...), which _guard_subst_put does not number (it returns 1 there).
# A text that leaves a quote, a $(...) or a backquote open, or holds a \` inside a backquote (a nested substitution), has no
# reading here, so it is read by the plain rules instead (_guard_subst_scan_naive): each $(...) by its own parentheses, the
# backquotes paired in order, nothing else (_GSE_NAIVE is then 1). _GSE_PLAIN=1 asks for the plain reading outright (_guard_folder_prep); <esc> 1
# is the read-only rule's reading of a backquote's body, unescaped (_guard_ro_in_subst).
_guard_subst_scan() { # <text> [esc] -> _GSE_*: the text's substitutions; a repeat of the last text and mode is read from that scan
  local esc="${2-}"
  [ "${_GSE_SET:-}" = 1 ] && [ "$_GSE_KEY" = "${_GSE_PLAIN:-}|$esc|$1" ] && return 0
  _GSE_KEY="${_GSE_PLAIN:-}|$esc|$1"; _GSE_SET=1
  if [ -n "${_GSE_PLAIN:-}" ]; then _guard_subst_scan_naive "$1" "$esc"; _GSE_NAIVE=1
  elif _guard_subst_scan_quoted "$1" "$esc"; then _GSE_NAIVE=0
  else _guard_subst_scan_naive "$1" "$esc"; _GSE_NAIVE=1; fi
  local k dn=0 m=0
  _GSE_NUM=()
  for k in "${!_GSE_K[@]}"; do [ "${_GSE_K[k]}" = '$' ] || continue; _GSE_NUM[k]=$dn; dn=$((dn + 1)); done
  for k in "${!_GSE_K[@]}"; do [ "${_GSE_K[k]}" = b ] || continue; _GSE_NUM[k]=$((dn + m)); m=$((m + 1)); done
}
_guard_subst_scan_quoted() { # <text> -> 0 when every quote, $(...) and backquote closes (entries in _GSE_*); 1 at one that does not
  local i=0 n c top nx j pv esc="${2-}"
  _GSE_T="$1"; n=${#1}
  _GSE_K=(); _GSE_S=(); _GSE_E=(); _GSE_BODY=(); _GSE_UP=(); _GSE_BQD=0
  _GSE_FK=(); _GSE_FE=(); _GSE_FD=(); _GSE_FN=0; _GSE_NP=0; _GSE_NB=0; _GSE_LASTX=-2
  while [ "$i" -lt "$n" ]; do
    c="${_GSE_T:i:1}"; top=""
    [ "$_GSE_FN" -eq 0 ] || top="${_GSE_FK[_GSE_FN - 1]}"
    if [ "$c" = '\' ]; then
      # An escaped backquote inside a backquote is a substitution nested in it, which this scan does not number: the
      # text is read by the plain rules. Outside one, \` is a plain backquote character, as in bash. With esc (the read-only
      # rule's reading of a backquote's body, _guard_ro_in_subst) it opens and closes nothing here: the body is unescaped and
      # judged on its own.
      [ "$esc" = 1 ] || [ "$_GSE_NB" -eq 0 ] || [ "${_GSE_T:i + 1:1}" != '`' ] || return 1
      i=$((i + 2)); continue
    fi
    case "$top" in
      Q) case "$c" in
           '"') _guard_subst_pop "$i" ;;
           '`') [ "$_GSE_NB" -eq 0 ] || return 1; _guard_subst_push B "$i" ;;
           '$') if [ "${_GSE_T:i + 1:1}" = '(' ]; then _guard_subst_push P "$i"; i=$((i + 2)); continue; fi ;;
         esac ;;
      B) case "$c" in
           '`') _guard_subst_pop "$i" ;;
           '$') if [ "${_GSE_T:i + 1:1}" = '(' ]; then _guard_subst_push P "$i"; i=$((i + 2)); continue; fi ;;
         esac ;;
      *) case "$c" in
           '`') [ "$_GSE_NB" -eq 0 ] || return 1; _guard_subst_push B "$i" ;;
           '"') _guard_subst_push Q "$i" ;;
           "'") j=$((i + 1)); while [ "$j" -lt "$n" ] && [ "${_GSE_T:j:1}" != "'" ]; do j=$((j + 1)); done
                [ "$j" -lt "$n" ] || return 1; i=$j ;;
           '$') nx="${_GSE_T:i + 1:1}"
                if [ "$nx" = '(' ]; then _guard_subst_push P "$i"; i=$((i + 2)); continue; fi
                if [ "$nx" = "'" ]; then
                  j=$((i + 2))
                  while [ "$j" -lt "$n" ] && [ "${_GSE_T:j:1}" != "'" ]; do
                    if [ "${_GSE_T:j:1}" = '\' ]; then j=$((j + 2)); else j=$((j + 1)); fi
                  done
                  [ "$j" -lt "$n" ] || return 1; i=$j
                fi ;;
           # a ( right after < or > opens a process substitution (an R frame, not an entry), so its ) can be told apart
           '(') pv=""; [ "$i" -eq 0 ] || pv="${_GSE_T:i - 1:1}"
                if [ "$pv" = '<' ] || [ "$pv" = '>' ]; then _guard_subst_push R "$i"
                elif [ "$top" = P ] || [ "$top" = R ]; then _GSE_FD[_GSE_FN - 1]=$((_GSE_FD[_GSE_FN - 1] + 1)); fi ;;
           ')') if [ "$top" = P ] || [ "$top" = R ]; then
                  _GSE_FD[_GSE_FN - 1]=$((_GSE_FD[_GSE_FN - 1] - 1))
                  [ "${_GSE_FD[_GSE_FN - 1]}" -gt 0 ] || { _guard_subst_pop "$i"; _GSE_LASTX=$i; }
                fi ;;
           # A # starts a comment at the start of a word. Right after a ) that closes a $(...), $((...)), <(...) or
           # >(...) it is part of the word (`echo $(true)#; x` runs x); after a subshell's or a group's ) it starts one.
           '#') pv=""; [ "$i" -eq 0 ] || pv="${_GSE_T:i - 1:1}"
                case "$pv" in
                  ')') [ "$((i - 1))" -ne "$_GSE_LASTX" ] ;;
                  ''|' '|$'\t'|$'\n'|';'|'&'|'|'|'('|'<'|'>') true ;;
                  *) false ;;
                esac && { j=$i; while [ "$j" -lt "$n" ] && [ "${_GSE_T:j:1}" != $'\n' ]; do j=$((j + 1)); done; i=$j; } ;;
         esac ;;
    esac
    i=$((i + 1))
  done
  [ "$_GSE_FN" -eq 0 ]
}
_guard_subst_push() { # <P, Q or B> <index of its opener>: a frame; a P or B is an entry, unless a P already holds it
  local kind="$1" at="$2" up=-1 e=-1 f
  for ((f = _GSE_FN - 1; f >= 0; f--)); do
    if [ "${_GSE_FE[f]}" -ge 0 ]; then up=${_GSE_FE[f]}; break; fi
  done
  case "$kind" in
    P) if [ "$_GSE_NP" -eq 0 ]; then e=${#_GSE_K[@]}; _GSE_K+=('$'); _GSE_S+=("$at"); _GSE_E+=(0); _GSE_BODY+=(""); _GSE_UP+=("$up"); fi
       _GSE_NP=$((_GSE_NP + 1)); [ "$_GSE_NB" -eq 0 ] || _GSE_BQD=1 ;;
    B) e=${#_GSE_K[@]}; _GSE_K+=(b); _GSE_S+=("$at"); _GSE_E+=(0); _GSE_BODY+=(""); _GSE_UP+=("$up"); _GSE_NB=$((_GSE_NB + 1)) ;;
  esac
  _GSE_FK[_GSE_FN]="$kind"; _GSE_FE[_GSE_FN]=$e; _GSE_FD[_GSE_FN]=1; _GSE_FN=$((_GSE_FN + 1))
}
_guard_subst_pop() { # <index of the closer>: the top frame ends there; a P or B that is an entry gets its end and its body
  local at="$1" f=$((_GSE_FN - 1)) e s
  e=${_GSE_FE[f]}
  case "${_GSE_FK[f]}" in
    P) _GSE_NP=$((_GSE_NP - 1)); [ "$e" -lt 0 ] || { s=${_GSE_S[e]}; _GSE_BODY[e]="${_GSE_T:s + 2:at - s - 2}"; } ;;
    B) _GSE_NB=$((_GSE_NB - 1)); s=${_GSE_S[e]}; _GSE_BODY[e]="${_GSE_T:s + 1:at - s - 1}" ;;
  esac
  [ "$e" -lt 0 ] || _GSE_E[e]=$((at + 1))
  _GSE_FN=$f
}
_guard_subst_scan_naive() { # <text> -> _GSE_*, by the plain rules: each $( from its own parentheses (outside another $(...)), the backquotes paired in order
  local t="$1" n i=0 c open=-1 bopen=-1 bidx=-1 dep=0 k p s esc="${2-}"
  local -a ks=() ss=() es=() bs=()
  _GSE_K=(); _GSE_S=(); _GSE_E=(); _GSE_BODY=(); _GSE_UP=(); _GSE_BQD=0
  n=${#t}
  while [ "$i" -lt "$n" ]; do
    c="${t:i:1}"
    # with esc, a backslash escapes the backquote or backslash after it, as bash reads a backquote's body: \` opens and closes nothing
    if [ "$esc" = 1 ] && [ "$c" = '\' ] && { [ "${t:i + 1:1}" = '`' ] || [ "${t:i + 1:1}" = '\' ]; }; then i=$((i + 2)); continue; fi
    if [ "$c" = '`' ]; then
      if [ "$bopen" -lt 0 ]; then
        bidx=${#_GSE_K[@]}; bopen=$i
        _GSE_K+=(b); _GSE_S+=("$i"); _GSE_E+=(0); _GSE_BODY+=("")
      else
        s=${_GSE_S[bidx]}; _GSE_E[bidx]=$((i + 1)); _GSE_BODY[bidx]="${t:s + 1:i - s - 1}"
        [[ "${_GSE_BODY[bidx]}" != *'$('* ]] || _GSE_BQD=1
        bopen=-1
      fi
    elif [ "$open" -lt 0 ]; then
      if [ "$c" = '$' ] && [ "${t:i + 1:1}" = '(' ]; then
        open=${#_GSE_K[@]}; _GSE_K+=('$'); _GSE_S+=("$i"); _GSE_E+=(0); _GSE_BODY+=("")
        dep=1; i=$((i + 2)); continue
      fi
    else
      case "$c" in
        '(') dep=$((dep + 1)) ;;
        ')') dep=$((dep - 1))
             if [ "$dep" -eq 0 ]; then s=${_GSE_S[open]}; _GSE_BODY[open]="${t:s + 2:i - s - 2}"; _GSE_E[open]=$((i + 1)); open=-1; fi ;;
      esac
    fi
    i=$((i + 1))
  done
  [ "$open" -lt 0 ] || { s=${_GSE_S[open]}; _GSE_BODY[open]="${t:s + 2}"; _GSE_E[open]=$n; }
  # a backquote nothing pairs with is no substitution
  if [ "$bopen" -ge 0 ]; then
    for ((k = 0; k < ${#_GSE_K[@]}; k++)); do
      [ "$k" -eq "$bidx" ] && continue
      ks+=("${_GSE_K[k]}"); ss+=("${_GSE_S[k]}"); es+=("${_GSE_E[k]}"); bs+=("${_GSE_BODY[k]}")
    done
    _GSE_K=("${ks[@]}"); _GSE_S=("${ss[@]}"); _GSE_E=("${es[@]}"); _GSE_BODY=("${bs[@]}")
  fi
  # each entry lies in the entry that holds it, if one does
  _GSE_UP=()
  for ((k = 0; k < ${#_GSE_K[@]}; k++)); do
    _GSE_UP[k]=-1
    for ((p = 0; p < ${#_GSE_K[@]}; p++)); do
      [ "$p" -ne "$k" ] && [ "${_GSE_S[p]}" -lt "${_GSE_S[k]}" ] && [ "${_GSE_S[k]}" -lt "${_GSE_E[p]}" ] && { _GSE_UP[k]=$p; break; }
    done
  done
}
# The text of each substitution in a command (_GSB), numbered as _guard_subst_scan numbers them: the $(...)s, then the backquotes.
_guard_subst_bodies() { # <command> -> _GSB
  local k
  _guard_subst_scan "$1"
  _GSB=()
  for k in "${!_GSE_K[@]}"; do _GSB[_GSE_NUM[k]]="${_GSE_BODY[k]}"; done
}
# The absolute paths a line's substitutions name (_GSC): each substitution's words, spelt out, that are absolute or start with ~.
_guard_subst_candidates() { # <commands> -> _GSC
  local b w
  local -; set -f
  _GSC=()
  _guard_subst_bodies "$1"
  for b in "${_GSB[@]}"; do
    _guard_spell "$b"
    for w in $_GSP; do
      case "$w" in /*|'~'|'~/'*) ;; *) continue ;; esac
      _guard_norm "${_GUARD_CWD:-$PWD}" "$w" || continue
      case " ${_GSC[*]} " in *" $_GN "*) ;; *) _GSC+=("$_GN") ;; esac
    done
  done
}
# The commands with each outermost substitution (one no other holds) replaced by the path (_GSR). [esc] as _guard_subst_scan's.
_guard_subst_replace() { # <commands> <path> [esc] -> _GSR
  local t="$1" p="$2" k out="" pos=0
  _guard_subst_scan "$1" "${3-}"
  for k in "${!_GSE_K[@]}"; do
    [ "${_GSE_UP[k]}" -lt 0 ] || continue
    out+="${t:pos:_GSE_S[k] - pos}$p"; pos=${_GSE_E[k]}
  done
  _GSR="$out${t:pos}"
}
# THE FOLDER CHECK: <test> judges a command text as the folder's rule reads it, called as <test> <the line as written> <the
# commands it runs> (a write rule reads its targets from the second; a name rule its names from the first). <names> is the
# folder's name as text: a substitution whose text names it refuses the line.
# ONE WORKING-OUT PER LINE: some fifteen rules call this on the same commands, so the spelt line, the substitutions' spelt
# bodies and the lines with each substitution's path put in are worked out once (_guard_folder_prep) and reused; worked out
# afresh per rule, a line of 20 substitutions took past the guard's time limit.
_guard_folder() { # <test> <names> <the line as written> <its commands> -> 0 when the line reaches the folder
  local test="$1" names="$2" raw="$3" cmds="$4" sp b spelt
  local -a bodies repl
  "$test" "$raw" "$cmds" && return 0
  _guard_folder_prep "$cmds"
  # a test may run this same check on a substitution's body (_guard_ro_in_subst), which reworks _GFP_*, so this line's copies are taken first
  spelt="$_GFP_SP"; bodies=("${_GFP_BODIES[@]}"); repl=("${_GFP_REPL[@]}")
  if [ "$spelt" != "$cmds" ]; then "$test" "$spelt" "$spelt" && return 0; fi
  for b in "${bodies[@]}"; do "$names" "$b" && return 0; done
  for sp in "${repl[@]}"; do "$test" "$sp" "$sp" && return 0; done
  return 1
}
# What _guard_folder reads off <commands>, kept for the next rule on the same commands: _GFP_SP the line spelt out,
# _GFP_BODIES each substitution's text spelt out, _GFP_REPL the spelt line with the substitutions' paths put in. Each
# substitution's paths that can lead to a protected place (_guard_subst_place_kept) are put in BY POSITION: line k has each
# substitution replaced by its k-th such path, or its first where it names fewer, and a substitution with none kept as
# written. So the lines are as many as the most paths one substitution names (one, mostly), not one per path, and every
# path is judged with every other substitution set to one of its own. THE LIMIT: a backquote holding a $(...) cannot be
# numbered against _guard_subst_bodies' order, and then every path makes a line of its own (slow, for that rare shape).
# TWO READINGS where they can differ: a text holding \` is read by the quote-aware scan and by the plain one, and both
# readings' bodies and lines are kept, so a rule refuses when either reading reaches its folder. _guard_lines hands on a
# backquote's body as a command of its own with its \` still escaped: the plain reading still pairs those, as main did,
# and the quote-aware one still sees past a \` that only stands for a backquote character.
# guard_classify clears it for each line it judges.
_guard_folder_prep() { # <commands>
  [ "${_GFP_SET:-}" = 1 ] && [ "$_GFP_KEY" = "$1" ] && return 0
  _GFP_KEY="$1"; _GFP_SET=1; _GFP_BODIES=(); _GFP_REPL=()
  _guard_spell "$1"; _GFP_SP="$_GSP"
  [[ "$1" == *'$('* || "$1" == *'`'* ]] || return 0
  _guard_folder_prep_pass "$1"
  [[ "$1" == *'\`'* ]] || return 0
  _GSE_PLAIN=1 _guard_folder_prep_pass "$1"
}
# One reading's share of _guard_folder_prep: its bodies and its lines with paths put in, added to _GFP_BODIES and _GFP_REPL.
_guard_folder_prep_pass() { # <commands>
  local w i k n maxk=0
  local -a kept=() all=() words
  _guard_subst_bodies "$1"
  local -a bodies=("${_GSB[@]}")
  for i in "${!bodies[@]}"; do
    _guard_spell "${bodies[i]}"; _GFP_BODIES+=("$_GSP")
    n=0
    read -r -d '' -a words <<< "$_GSP" || true
    for w in "${words[@]}"; do
      case "$w" in /*|'~'|'~/'*) ;; *) continue ;; esac
      _guard_norm "${_GUARD_CWD:-$PWD}" "$w" || continue
      _guard_subst_place_kept "$_GN" || continue
      kept[i]+="$_GN"$'\n'; all+=("$_GN")
      n=$((n + 1))
    done
    [ "$n" -le "$maxk" ] || maxk="$n"
  done
  [ "$maxk" -gt 0 ] || return 0
  for ((k = 1; k <= maxk; k++)); do
    _GSPUT=()
    for i in "${!kept[@]}"; do
      mapfile -t words <<< "${kept[i]%$'\n'}"
      if [ "$k" -le "${#words[@]}" ]; then _GSPUT[i]="${words[k-1]}"; else _GSPUT[i]="${words[0]}"; fi
    done
    if ! _guard_subst_put "$1"; then
      for w in "${all[@]}"; do _guard_subst_replace "$1" "$w"; _guard_spell "$_GSR"; _GFP_REPL+=("$_GSP"); done
      return 0
    fi
    _guard_spell "$_GSR"; _GFP_REPL+=("$_GSP")
  done
}
# The commands with substitution i replaced by _GSPUT[i] where that is set (_GSR), i in _guard_subst_bodies' order. 1, nothing
# made, when a backquote holds a $(...): that one is not numbered (see _guard_subst_scan).
_guard_subst_put() { # <commands> -> _GSR
  local t="$1" k num out="" pos=0
  _guard_subst_scan "$1"
  [ "$_GSE_BQD" -eq 0 ] || return 1
  for k in "${!_GSE_K[@]}"; do
    num=${_GSE_NUM[k]}
    [ -n "${_GSPUT[num]:-}" ] || continue
    [ "${_GSE_S[k]}" -ge "$pos" ] || continue
    out+="${t:pos:_GSE_S[k] - pos}${_GSPUT[num]}"; pos=${_GSE_E[k]}
  done
  _GSR="$out${t:pos}"
}
# Can a substitution's path lead to a protected place? Every one is under the home folder, an XDG folder, a workspace or a
# git checkout (a read-only repo's): a path under the first ones, or above one (`$(printf %s /home)/u/...`), or inside a
# folder that holds a workspace.yaml or a .git, is kept; one beside them all (/tmp, /dev, the system's folders) is not worth
# a pass of every rule. THE LIMIT: a protected place reached through a path none of these leads to is not followed.
_guard_subst_place_kept() { # <absolute path> -> 0 when it can lead to a protected place
  local r d="$1"
  for r in "${HOME:-}" "${XDG_DATA_HOME:-}" "${XDG_STATE_HOME:-}" "${XDG_CONFIG_HOME:-}" "${XDG_RUNTIME_DIR:-}" "${CEL_WORKSPACE:-}"; do
    [ -n "$r" ] || continue
    r="${r%/}"
    [ "$1" = "$r" ] || [[ "$1" == "$r"/* ]] || [[ "$r" == "${1%/}"/* ]] || [ "$1" = / ] && return 0
  done
  while [ -n "$d" ] && [ "$d" != / ]; do
    [ -e "$d/workspace.yaml" ] || [ -e "$d/.git" ] && return 0
    d="${d%/*}"
  done
  return 1
}
# The Hermes peer token rule as one test: a name in the line as written, or a word of its commands that points at a token.
_guard_hermes_token_reach() { _guard_names_hermes_token "$1" || _guard_cmd_names_hermes_token "$2"; }
# A COMMAND THAT READS, COPIES OR PACKS A WHOLE TREE, by its verb (one
# normalised command: _guard_segments has taken sudo, env, xargs, bash -c
# and the like off its front).
_guard_tree_kind() { # <a command's words...> -> 0 and _GTK (search, find, pack or copy) when it is one
  local v="${1##*/}" f=" ${*:2} "
  _GTK=""
  case "$v" in
    rg|ag|ack|rgrep|ugrep) _GTK=search ;;
    grep|egrep|fgrep|zgrep) [[ "$f" =~ \ (-[A-Za-z]*[rR][A-Za-z]*|--(dereference-)?recursive|-[A-Za-z]*d\ ?recurse|--directories[=\ ]recurse)\  ]] && _GTK=search ;;
    git) [[ "$f" == *' grep '* && "$f" == *' --no-index '* ]] && _GTK=search ;;
    find|fd|fdfind) _GTK=find ;;
    # reading an archive (x, t) is not reading a tree
    tar|bsdtar) [[ "$f" =~ ^\ [A-Za-z]*[xt]|\ (-[A-Za-z]*[xt][A-Za-z]*|--extract|--get|--list)\  ]] || _GTK=pack ;;
    zip|7z|7za) _GTK=pack ;;
    cp) [[ "$f" =~ \ (-[A-Za-z]*[rRa][A-Za-z]*|--recursive|--archive)\  ]] && _GTK=copy ;;
    scp) [[ "$f" =~ \ (-[A-Za-z]*r[A-Za-z]*|--recursive)\  ]] && _GTK=copy ;;
    # diff has no destination: both its folders are read
    diff) [[ "$f" =~ \ (-[A-Za-z]*r[A-Za-z]*|--recursive)\  ]] && _GTK=read ;;
    rsync|mv) _GTK=copy ;;
  esac
  [ -n "$_GTK" ]
}
# Does a search or find name a folder of its own? One that does not reads
# the folder it runs in. Counted cautiously: an option that may take the
# next word takes it, so a doubtful line reads its own folder.
_guard_tree_names_root() { # <verb> <the words after it...> -> 0 when it does
  local verb="$1" w
  local -i skip=0 n=0 need=1
  shift
  # git grep: the words after `grep`
  if [ "$verb" = git ]; then while [ $# -gt 0 ] && [ "$1" != grep ]; do shift; done; [ $# -eq 0 ] || shift; fi
  if [ "$verb" = find ]; then
    for w in "$@"; do case "$w" in -[HLP]|-O*) ;; -*|'('|'!') return 1 ;; *) return 0 ;; esac; done
    return 1
  fi
  for w in "$@"; do
    if [ "$skip" = 1 ]; then skip=0; continue; fi
    case "$w" in
      --regexp|--file) need=0; skip=1 ;;
      --regexp=*|--file=*|--files) need=0 ;;
      --*=*) ;;
      --glob|--iglob|--type|--type-not|--type-add|--max-count|--max-depth|--maxdepth|--threads|--context|--after-context|--before-context|--include|--exclude|--exclude-dir|--exclude-from|--ignore-file|--color|--colors|--sort|--sortr|--encoding|--engine|--pre|--replace|--extension|--max-filesize|--max-columns) skip=1 ;;
      --*) ;;
      -*[ef]) need=0; skip=1 ;;
      -*[gtTABCmMjdE]) skip=1 ;;
      -*) ;;
      *) n+=1 ;;
    esac
  done
  [ "$n" -gt "$need" ]
}
# What may take a find's output without opening the files it names.
_GUARD_TREE_VIEWERS=' head tail wc sort uniq grep egrep fgrep cut tr column nl less more cat tee sed awk jq fmt tac echo true '
_guard_store_reached() { # <store folder> <command> <its commands, spelt out> -> 0 and _GSR_WHY (in, glob, unknown or tree) when a word reaches the store
  local store="$1" raw="$2" sp="$3" U="$_GUARD_U" dh="${XDG_DATA_HOME:-$HOME/.local/share}"
  local re='(^|[^A-Za-z0-9_.-])(e?grep|[fz]grep|rgrep|ugrep|rg|ag|ack|find|fd|fdfind|(bsd)?tar|zip|7za?|cp|rsync|scp|diff|mv)([^A-Za-z0-9_-]|$)'
  [[ "$sp" == *"$U"* || "$sp" == *[*?[]* || "$sp" == *$'\005'* || "$sp" =~ $re ]] || return 1
  local w d k t v r S DH head pat kind verb rest IFS=$' \t\n'
  local -i i j n last pati handed=0 fed=0 blind=0 near=0 readers=0 hit
  local -a ds bases nb words ek=() ep=() ex=() res pats parts
  local -; set -f
  # is what a find prints handed on - to a $(...), down a pipe to anything
  # but a viewer, or to a command of its own (-exec, -ok, -delete)? Read off
  # the WHOLE line, raw and spelt, whatever the verb and however the line
  # splits (`\;`, `\( ... \)`): fail closed.
  [[ "$raw" != *'$('* && "$raw" != *'`'* && "$raw" != *'<('* ]] || handed=1
  t="${raw//|&/|}"; re='\|[[:space:]]*([^[:space:]|;&()]+)'
  while [[ "$t" =~ $re ]]; do
    v="${BASH_REMATCH[1]##*/}"; t="${t#*"${BASH_REMATCH[0]}"}"
    [[ "$_GUARD_TREE_VIEWERS" == *" $v "* ]] || handed=1
    case "$v" in xargs|parallel) fed=1 ;; esac
  done
  re='(^|[^A-Za-z0-9_-])-(exec|execdir|ok|okdir|delete|fprint[a-z0-9]*|fls)([^A-Za-z0-9_-]|$)'
  [[ ! "$raw" =~ $re && ! "$sp" =~ $re ]] || handed=1
  # every word that needs its place known: ek its kind (w a glob, u a word
  # with an unknown part, r a tree reader's folder, p any other plain word),
  # ep its plain start made absolute, ex the pattern after that start
  _guard_walk "$sp"
  for i in "${!_GW_SEG[@]}"; do
    if [[ "${_GW_DIRS[i]}" == *$'\t'* ]]; then IFS=$'\t' read -r -a ds <<< "${_GW_DIRS[i]}"; else ds=("${_GW_DIRS[i]}"); fi
    # shellcheck disable=SC2206 # word splitting is the point; globbing is off
    words=(${_GW_SEG[i]})
    n=${#words[@]}; [ "$n" -gt 0 ] || continue
    verb="${words[0]##*/}"; kind=""; bases=("${ds[@]}"); last=-1
    if _guard_tree_kind "${words[@]}"; then
      kind="$_GTK"
      # a find that only prints, to the pane or a viewer, opens nothing -
      # one with a word the line gives no value for may do anything
      if [ "$kind" = find ] && [ "$handed" = 0 ]; then
        case " ${words[*]} " in
          *"$U"*|*' -x '*|*' --exec '*|*' -X '*|*' --exec-batch '*) ;;
          *) kind="" ;;
        esac
      fi
    fi
    [ -z "$kind" ] || readers+=1
    # a search's first plain word is what it looks for, not a folder -
    # unless an option before it (-e, -f, --files) already said what
    pati=-1
    if [ "$kind" = search ]; then
      j=1
      [ "$verb" != git ] || for ((j = 1; j < n; j++)); do [ "${words[j]}" != grep ] || { j+=1; break; }; done
      for ((; j < n; j++)); do
        case "${words[j]}" in
          --regexp*|--file|--file=*|--files*) break ;;
          --*) ;;
          -*[ef]*) break ;;
          -*) ;;
          *) pati=$j; break ;;
        esac
      done
    fi
    # cp, mv, rsync, scp INTO a folder read nothing under it
    if [ "$kind" = copy ] && [[ " ${words[*]} " != *' -t '* && " ${words[*]} " != *' --target-directory'* ]]; then
      for ((j = n - 1; j > 0; j--)); do
        [[ "${words[j]}" == -* || "${words[j]}" == *[\<\>]* || "${words[j - 1]}" =~ ^[0-9]*(\>\>?|\<)$ ]] || { last=$j; break; }
      done
    fi
    for ((j = 0; j < n; j++)); do
      [ "$j" != "$pati" ] || continue
      w="${words[j]}"
      # tar -C <folder>: the words after it are read from there
      if [ "$kind" = pack ] && { [ "$w" = -C ] || [ "$w" = --directory ]; }; then
        j+=1; w="${words[j]:-}"; nb=()
        [[ "$w" != *"$U"* ]] || blind=1
        for d in "${bases[@]}"; do ! _guard_norm "$d" "$w" || nb+=("$_GN"); done
        bases=("${nb[@]}"); continue
      fi
      w="${w#*=}"; w="${w##*[<>]}"
      [ -n "$w" ] || continue
      if [[ "$w" == *"$U"* || "$w" == *[*?[]* || "$w" == *$'\005'* ]]; then
        k=w
        if [[ "$w" == *"$U"* ]]; then k=u; [ -z "$kind" ] || [[ "${words[j]}" == -* ]] || blind=1; fi
        # the plain head (the parts before the first wildcard, extended
        # group or unknown) and the rest, the group as bash reads it
        _guard_glob_prefix "$w"; head="${_GGP%%\$*}"
        if [[ "$head" == */* ]]; then head="${head%/*}"; pat="${w#"$head"}"; pat="${pat#/}"; [ -n "$head" ] || head=/
        else pat="$w"; head=.; fi
        _guard_extglob_word "$pat"; pat="$_GXW"
        for d in "${ds[@]}"; do ! _guard_norm "$d" "$head" || { ek+=("$k"); ep+=("$_GN"); ex+=("$pat"); }; done
        continue
      fi
      [ "$j" -gt 0 ] && [[ "${words[j]}" != -* ]] || continue
      if [ -n "$kind" ]; then [ "$j" != "$last" ] || continue; k=r
      else case "$verb" in cd|pushd|popd) continue ;; esac; k=p; fi
      for d in "${bases[@]}"; do ! _guard_norm "$d" "$w" || { ek+=("$k"); ep+=("$_GN"); ex+=(""); }; done
    done
    case "$kind" in search|find)
      _guard_tree_names_root "$verb" "${words[@]:1}" || for d in "${ds[@]}"; do
        [ "$d" = '?' ] || { ek+=(r); ep+=("$d"); ex+=(""); }
      done ;;
    esac
  done
  [ "${#ep[@]}" -gt 0 ] || return 1
  mapfile -t res < <(_guard_resolve "$store" "$dh" "${ep[@]}")
  [ "${#res[@]}" -eq $(( ${#ep[@]} + 2 )) ] || res=("$store" "$dh" "${ep[@]}")
  S="${res[0]:-$store}" DH="${res[1]:-$dh}"
  for i in "${!ep[@]}"; do
    r="${res[i + 2]:-${ep[i]}}"; r="${r%/}"; [ -n "$r" ] || r=/
    if [ "$r" = "$S" ] || [[ "$r" == "$S"/* ]]; then _GSR_WHY=in; return 0; fi
    [ "$r" = / ] || [[ "$S" == "$r"/* ]] || continue
    case "${ek[i]}" in
      r) _GSR_WHY=tree; return 0 ;;
      p) if [ "$r" = "${S%/*}" ] || [ "$r" = "$DH" ]; then near=1; fi ;;
      *)
        [ "${ek[i]}" = w ] || [ "$r" = "$DH" ] || [[ "$r" == "$DH"/* ]] || continue
        rest="${S#"$r"}"; pat="${ex[i]//"$U"/*}"
        IFS=/ read -r -a pats <<< "$pat"
        IFS=/ read -r -a parts <<< "${rest#/}"
        hit=1
        for j in "${!pats[@]}"; do
          [ "$j" -lt "${#parts[@]}" ] || break
          _guard_ext_match "${parts[j]}" "${pats[j]}" || { hit=0; break; }
        done
        [ "$hit" = 1 ] || continue
        if [ "${ek[i]}" = u ]; then _GSR_WHY=unknown; else _GSR_WHY=glob; fi
        return 0 ;;
    esac
  done
  # a tree reader whose folder the line gives no value for, on a line that
  # names the cel data folder or its data home
  if [ "$near" = 1 ] && [ "$readers" -gt 0 ] && { [ "$blind" = 1 ] || [ "$fed" = 1 ]; }; then _GSR_WHY=tree; return 0; fi
  return 1
}

# A GIT WRITE anywhere in the line. `git -C <dir> commit`, `git --git-dir=x
# push`, `git -c k=v merge`: the verb is no longer adjacent to `git`, so those
# options are stripped before matching. Callers that care WHERE the write
# lands look at the original command, since -C is exactly how a command
# reaches into another checkout.
_guard_git_writes() { # <command> -> 0 when it writes to a git repository
  local norm="$1" re='git( +-C +[^ ]+| +--git-dir=[^ ]+| +--work-tree=[^ ]+| +-c +[^ ]+)+'
  while [[ "$norm" =~ $re ]]; do norm="${norm/"${BASH_REMATCH[0]}"/git}"; done
  case "$norm" in
    *git\ commit*|*git\ push*|*git\ merge*|*git\ rebase*|*git\ reset*|*git\ revert*|\
    *git\ cherry-pick*|*git\ am\ *|*git\ apply*|*git\ stash*|*git\ checkout*|*git\ switch*|\
    *git\ restore*|*git\ add\ *|*git\ rm\ *|*git\ mv\ *|*git\ tag\ *|*git\ worktree\ *|\
    *git\ branch\ -[dDmM]*|*git\ branch\ --delete*|*git\ branch\ --move*|*git\ clean*) return 0;;
  esac
  return 1
}

# A REGROUP RUN FOR REAL: a piece of the line runs cel agent regroup and is not
# a --dry-run (any of its other forms, --undo included, is real).
_guard_regroup_real() { # <command> -> 0 when a piece runs cel agent regroup for real
  local seg
  while IFS= read -r seg || [ -n "$seg" ]; do
    [[ "$seg" =~ ^cel\ agent\ regroup([[:space:]]|$) ]] || continue
    [[ " $seg " == *" --dry-run "* ]] || return 0
  done < <(_guard_segments "$1")
  return 1
}

# A SOLO AGENT IS THE BUILDER: it edits, commits, pushes, opens PRs, makes its
# own git worktrees and runs its own subagents. What it does NOT do is start
# other Celestial agents or panes (a reviewer for its own PR excepted), review
# its own PR, or merge by hand: the solo merge door is `cel pr land`, which
# checks review of the exact head and CI.
_guard_solo() { # <command> -> allow | deny <reason>
  if _guard_starts "$1" 'cel agent (start|restart) (orchestrator|root|core|solo|lead)' 'herdr agent start' 'herdr worktree (create|open)'; then
    printf 'deny a solo agent starts no other Celestial agents or panes (only `cel agent start reviewer` for its own PR)'
    return 0
  fi
  if _guard_starts "$1" 'cel pr review'; then
    printf 'deny a solo agent does not review its own PR - its reviewer records the verdict'
    return 0
  fi
  if _guard_starts "$1" 'gh pr merge' 'gh api .*pulls/[0-9]+/merge' 'tea (pr|pulls|pull) (merge|m)' 'curl .*/pulls/[0-9]+/merge[^ ]*'; then
    printf 'deny a solo agent merges through `cel pr land <repo>#<pr>`, which checks policy, review of the exact head and CI before it merges'
    return 0
  fi
  # Nor does it change its forge by hand at all - close, delete, branch
  # protection, merge: `cel pr open` opens PRs and `cel pr land` merges them.
  if _guard_forge_raw_write "$1"; then
    printf 'deny a solo agent changes its forge only through `cel pr`, `cel ci` and `cel pr land`, never curl at its API or tea'
    return 0
  fi
  printf allow
}

# CORE COORDINATES; IT DOES NOT BUILD. It is orchestrator-class (every
# repository and GitHub write an orchestrator is refused, it is refused too),
# and on top of that the verbs that belong to a PRODUCT's agent are refused
# here, before guard_classify's blanket allow of `cel`: landing and review
# verdicts, starting reviewers, and the box's own configuration and release
# (`cel mode` is core's one config write, and it is a `cel` command, so it
# passes).
_guard_core() { # <command> -> deny <reason>, or nothing
  if _guard_starts "$1" 'cel pr (land|review)' 'cel spike'; then
    printf 'deny core coordinates; the product'"'"'s own agent builds, reviews and lands - ask it: cel inbox send <product>-orch "<what you want>" --workspace <w>'
    return 0
  fi
  if _guard_starts "$1" 'cel pr (close|ready)' 'cel ci rerun'; then
    printf 'deny core closes, readies and reruns nothing on a forge; the product'"'"'s own agent does - ask it: cel inbox send <product>-orch "<what you want>" --workspace <w>'
    return 0
  fi
  # Reviewers are the product agent's to start and relaunch - as `cel run
  # reviewer` (with or without --restart) was refused before the rename, so
  # are `cel agent start|restart reviewer`. Retiring one (`cel agent stop
  # reviewer`, once `cel sessions retire-reviewer`) stays core's: it refuses
  # a working reviewer, and core clears stale ones with it.
  if _guard_starts "$1" 'cel agent (start|restart) reviewer' 'herdr agent start' 'herdr worktree (create|open|remove)'; then
    printf 'deny core starts product agents only (cel agent start orchestrator --product <p> --workspace <w>, add --restart to relaunch one); reviewers - starting and restarting them - are the product agent'"'"'s'
    return 0
  fi
  if _guard_starts "$1" 'cel (learn|release|promote|update|setup)'; then
    printf 'deny core'"'"'s only configuration write is cel mode; box configuration, learnings and releases are the owner'"'"'s (or the celestial product agent'"'"'s)'
    return 0
  fi
}

# Shell writes to files under repos/ - the spellings an agent uses.
_guard_shell_edits_repos() { # <command> -> 0 when it edits under repos/
  case "$1" in
    *sed\ -i*repos/*|*perl\ -pi*repos/*|*\>\ *repos/*|*\>\>\ *repos/*|*tee\ *repos/*|\
    *rm\ *repos/*|*mv\ *repos/*|*cp\ *repos/*|*touch\ *repos/*|*mkdir\ *repos/*|*chmod\ *repos/*|\
    *truncate\ *repos/*|*install\ *repos/*|*rsync\ *repos/*|*ln\ *repos/*) return 0;;
  esac
  return 1
}

# ── team members (CEL_ROLE=member; lib/run.sh `cel agent start member`) ─────────────
# A member is scoped by its launch: CEL_TEAM (the feature), CEL_TEAM_ROLE,
# CEL_TEAM_MEMBER (its alias), CEL_WORKSPACE and, for a builder,
# CEL_TEAM_BRANCH. Without a whole scope everything is refused.
#
# A BUILDER writes its own worktree (<team>/wt/<alias>) and nothing else - a
# shell write may also go to /tmp - commits there, and pushes ONLY
# `git push origin <its branch>` (or HEAD:<its branch>). It opens no PR and
# lands nothing: the lead integrates. Every OTHER role reads repositories and
# writes only <team>/artifacts/<role>/ and <team>/notes/<alias>/ (a product
# member also brief.md and acceptance.yaml); team.json, events, verdicts,
# packets, contracts and launch/ change only through `cel team` verbs.
# No member merges, lands, starts or stops an agent or pane, reads a token or
# writes to a forge by hand, and git runs only from a list of known verbs: an
# unknown one may be an alias for anything.
_GUARD_TEAM_READONLY_ROLES=' product design qa platform release analyst '
_GUARD_MEMBER_NO_SCOPE='deny a team member without a whole launch scope (CEL_TEAM, CEL_TEAM_ROLE, CEL_TEAM_MEMBER, CEL_WORKSPACE, and a builder'"'"'s CEL_TEAM_BRANCH) has no scope - ask the lead to retire it and add it again (cel team add)'

_guard_member_scope() { # -> 0 and _GM_* set, or 1
  _GM_TEAM="${CEL_TEAM:-}" _GM_ROLE="${CEL_TEAM_ROLE:-}" _GM_ME="${CEL_TEAM_MEMBER:-}" _GM_BRANCH="${CEL_TEAM_BRANCH:-}"
  [[ "$_GM_TEAM" =~ ^[a-z0-9][a-z0-9-]{1,40}$ ]] && [[ "$_GM_ME" =~ ^[a-z0-9][a-z0-9_-]*$ ]] \
    && [[ "${CEL_WORKSPACE:-}" == /* ]] || return 1
  if [ "$_GM_ROLE" = builder ]; then
    [[ "$_GM_BRANCH" =~ ^team/"$_GM_TEAM"/[A-Za-z0-9._-]+$ ]] || return 1
  else
    [[ "$_GUARD_TEAM_READONLY_ROLES" == *" $_GM_ROLE "* ]] || return 1
  fi
  local -a r
  mapfile -t r < <(_guard_resolve "$CEL_WORKSPACE/.cel/teams/$_GM_TEAM" "$CEL_WORKSPACE/.cel/teams/$_GM_TEAM/wt/$_GM_ME" "$CEL_WORKSPACE")
  _GM_TDIR="${r[0]:-}" _GM_WT="${r[1]:-}" _GM_WS="${r[2]:-}"
  [ -n "$_GM_TDIR" ] && [ -n "$_GM_WT" ] && [ -n "$_GM_WS" ]
}

# gh api with a write: a request body (--input), a mutation of a graphql call, or a method other than GET with the fields of a
# request that has any; an explicit GET sends its fields as the query, so it reads. A graphql call reads unless its query mutates
# or is read from a file, which the guard cannot see into.
_guard_gh_api_writes() { # <command>
  local seg w method="" i n fields=0 input=0
  while IFS= read -r seg || [ -n "$seg" ]; do
    case "$seg" in "gh api"|"gh api "*) ;; *) continue ;; esac
    local -a t; read -r -a t <<< "$seg"; n=${#t[@]}
    method=""; fields=0; input=0
    for ((i = 2; i < n; i++)); do
      w="${t[i]}"
      case "$w" in
        -X|--method) method="${t[i+1]:-}" ;;
        --method=*) method="${w#--method=}" ;;
        -X?*) method="${w#-X}" ;;
        --input|--input=*) input=1 ;;
        -f|-F|--field|--field=*|--raw-field|--raw-field=*|-f?*|-F?*) fields=1 ;;
      esac
    done
    [ "$input" = 0 ] || return 0
    if [ "${t[2]:-}" = graphql ]; then
      case "${seg,,}" in *mutation*) return 0 ;; esac
      case "$seg" in *=@*) return 0 ;; esac
      continue
    fi
    case "${method^^}" in
      "") [ "$fields" = 0 ] || return 0 ;;
      GET) ;;
      *) return 0 ;;
    esac
  done < <(_guard_segments "$1")
  return 1
}

# May this member write this (absolute, resolved) path? <how>: tool for the
# native edit tools, bash for a shell write.
_guard_member_may_write() { # <path> <tool|bash>
  local p="$1"
  if [ "$2" = bash ]; then
    case "$p" in /dev/null|/dev/stdout|/dev/stderr|/dev/tty|/dev/fd/*) return 0 ;; esac
  fi
  if [ "$_GM_ROLE" = builder ]; then
    case "$p" in
      "$_GM_WT/.git"|"$_GM_WT/.git/"*) return 1 ;;
      "$_GM_WT"|"$_GM_WT/"*) return 0 ;;
    esac
    # Scratch, but never the workspace - which may itself sit under /tmp.
    if [ "$2" = bash ]; then
      case "$p" in "$_GM_WS"|"$_GM_WS/"*) return 1 ;; /tmp/*|"${TMPDIR:-/tmp}"/*) return 0 ;; esac
    fi
    return 1
  fi
  case "$p" in
    "$_GM_TDIR/artifacts/$_GM_ROLE"|"$_GM_TDIR/artifacts/$_GM_ROLE/"*) return 0 ;;
    "$_GM_TDIR/notes/$_GM_ME"|"$_GM_TDIR/notes/$_GM_ME/"*) return 0 ;;
  esac
  if [ "$_GM_ROLE" = product ]; then
    case "$p" in "$_GM_TDIR/brief.md"|"$_GM_TDIR/acceptance.yaml") return 0 ;; esac
  fi
  return 1
}
_guard_member_where() { # -> where this member may write, for a refusal
  if [ "$_GM_ROLE" = builder ]; then
    printf 'a builder writes only in its own worktree, %s (a shell write also /tmp)' "$_GM_WT"
  else
    printf 'a %s team member writes only under %s/artifacts/%s/ and %s/notes/%s/%s - team.json, events, verdicts, packets, contracts and launch/ change only through cel team verbs' \
      "$_GM_ROLE" "$_GM_TDIR" "$_GM_ROLE" "$_GM_TDIR" "$_GM_ME" "$([ "$_GM_ROLE" != product ] || printf ' (and brief.md, acceptance.yaml)')"
  fi
}

# WHAT A SHELL COMMAND WRITES: its redirection targets and the file
# arguments of the commands that write files. `?` = it writes, but where
# cannot be told from the text (wget without -O, patch, tar x, unzip).
# Interpreters (python -c, node -e, a script) are not parsed: a tripwire.
_guard_seg_targets() { # <segment> -> one word per line
  local -a t a=() args pos
  read -r -a t <<< "$1"
  local i n=${#t[@]} w pre post cmd tgt inplace script
  for ((i = 0; i < n; i++)); do
    w="${t[i]}"
    if [[ "$w" == *'>'* ]]; then
      pre="${w%%>*}"; post="${w#*>}"; post="${post#>}"; post="${post#|}"
      [[ "$pre" =~ ^[0-9]*$ ]] || a+=("$pre")
      if [ -z "$post" ]; then i=$((i + 1)); post="${t[i]:-?}"; fi
      printf '%s\n' "$post"
    elif [[ "$w" == *'<'* ]]; then
      pre="${w%%<*}"; [ -z "$pre" ] || a+=("$pre")
      [ -n "${w##*<}" ] || i=$((i + 1))
    else
      a+=("$w")
    fi
  done
  [ "${#a[@]}" -gt 0 ] || return 0
  cmd="${a[0]##*/}"; args=("${a[@]:1}"); pos=(); n=${#args[@]}
  case "$cmd" in
    tee)
      for w in "${args[@]}"; do [[ "$w" == -* ]] || printf '%s\n' "$w"; done ;;
    cp|mv|install|ln|rsync)
      tgt=""
      for ((i = 0; i < n; i++)); do
        w="${args[i]}"
        case "$w" in
          -t|--target-directory) tgt="${args[i+1]:-?}"; i=$((i + 1)) ;;
          --target-directory=*) tgt="${w#*=}" ;;
          -S|--suffix|-m|--mode|-o|--owner|-g|--group) i=$((i + 1)) ;;
          -*) ;;
          *) pos+=("$w") ;;
        esac
      done
      if [ -n "$tgt" ]; then printf '%s\n' "$tgt"
      elif [ "${#pos[@]}" -ge 2 ]; then printf '%s\n' "${pos[${#pos[@]}-1]}"
      else printf '?\n'; fi ;;
    rm|rmdir|touch|mkdir|truncate|unlink|shred)
      for ((i = 0; i < n; i++)); do
        w="${args[i]}"
        case "$w" in
          -s|--size|-m|--mode|-r|--reference|-n|--iterations) i=$((i + 1)) ;;
          -*) ;;
          *) printf '%s\n' "$w" ;;
        esac
      done ;;
    chmod|chown|chgrp)
      for w in "${args[@]}"; do [[ "$w" == -* ]] || pos+=("$w"); done
      [[ " ${args[*]} " == *" --reference="* ]] || pos=("${pos[@]:1}")
      [ "${#pos[@]}" -eq 0 ] || printf '%s\n' "${pos[@]}" ;;
    sed|perl)
      inplace=0 script=0
      for ((i = 0; i < n; i++)); do
        w="${args[i]}"
        case "$w" in
          --in-place*) inplace=1 ;;
          -e|--expression|-f|--file) script=1; i=$((i + 1)) ;;
          --*) ;;
          -*)
            [[ "$w" != -*i* ]] || inplace=1
            if [ "$cmd" = perl ] && [[ "$w" == -*e ]]; then script=1; i=$((i + 1)); fi ;;
          *) pos+=("$w") ;;
        esac
      done
      if [ "$inplace" = 1 ]; then
        [ "$script" = 1 ] || pos=("${pos[@]:1}")
        if [ "${#pos[@]}" -gt 0 ]; then printf '%s\n' "${pos[@]}"; else printf '?\n'; fi
      fi ;;
    dd)
      for w in "${args[@]}"; do case "$w" in of=*) printf '%s\n' "${w#of=}" ;; esac; done ;;
    curl)
      for ((i = 0; i < n; i++)); do
        w="${args[i]}"
        case "$w" in
          -o|--output) printf '%s\n' "${args[i+1]:-?}"; i=$((i + 1)) ;;
          --output=*) printf '%s\n' "${w#*=}" ;;
          -O|--remote-name|--remote-name-all) printf '?\n' ;;
        esac
      done ;;
    wget)
      tgt='?'
      for ((i = 0; i < n; i++)); do
        w="${args[i]}"
        case "$w" in
          -O|--output-document) tgt="${args[i+1]:-?}"; i=$((i + 1)) ;;
          --output-document=*) tgt="${w#*=}" ;;
          -*O-) tgt=- ;;
          -*O?*) tgt="${w#*O}" ;;
        esac
      done
      [ "$tgt" = - ] || printf '%s\n' "$tgt" ;;
    patch|unzip) printf '?\n' ;;
    tar) if [[ " ${args[*]} " =~ \ (-?[A-Za-z]*x[A-Za-z]*|--extract|--get)\  ]]; then printf '?\n'; fi ;;
  esac
  return 0
}

# Every write target of the walked command, against every directory it may
# run in, must be one this member may write.
_guard_member_targets() { # (after _guard_walk) -> deny <reason>, or nothing
  local i t d k r
  local -a ds abs=() src=() res
  for i in "${!_GW_SEG[@]}"; do
    IFS=$'\t' read -r -a ds <<< "${_GW_DIRS[i]}"
    while IFS= read -r t; do
      [ -n "$t" ] || continue
      if [ "$t" = '?' ]; then
        printf 'deny %s - and where `%s` writes cannot be told' "$(_guard_member_where)" "${_GW_SEG[i]}"; return 0
      fi
      for d in "${ds[@]}"; do
        _guard_norm "$d" "$t" || { printf 'deny %s - and where %s is (in `%s`) cannot be told' "$(_guard_member_where)" "$t" "${_GW_SEG[i]}"; return 0; }
        abs+=("$_GN"); src+=("$t")
      done
    done < <(_guard_seg_targets "${_GW_SEG[i]}")
  done
  [ "${#abs[@]}" -gt 0 ] || return 0
  mapfile -t res < <(_guard_resolve "${abs[@]}")
  for k in "${!abs[@]}"; do
    for r in "${res[k]:-${abs[k]}}"; do
      _guard_member_may_write "$r" bash \
        || { printf 'deny %s - not %s' "$(_guard_member_where)" "${src[k]}"; return 0; }
    done
  done
}

# git for a member: a known verb, known global options only, and for a
# builder a write only inside its own worktree.
_GUARD_GIT_READ=' status log diff show fetch rev-parse rev-list ls-files ls-tree ls-remote cat-file blame annotate grep describe shortlog merge-base name-rev show-ref for-each-ref version help count-objects check-ignore check-attr cherry range-diff whatchanged var diff-tree diff-files diff-index '
_GUARD_GIT_BUILD=' add commit restore rm mv checkout switch reset rebase merge cherry-pick revert apply am clean pull '
_guard_member_git() { # <segment> <dirs, tab-separated> -> deny <reason>, or nothing
  local seg="$1" w kv verb="" kind="" cdir="" i n d listing key builder=0
  local -a t args pos=() ds locs=() res
  [ "$_GM_ROLE" != builder ] || builder=1
  read -r -a t <<< "$seg"; n=${#t[@]}; i=1
  while [ "$i" -lt "$n" ]; do
    w="${t[i]}"
    case "$w" in
      -C) cdir="${t[i+1]:-}"; [ -n "$cdir" ] || { printf 'deny git -C names no directory'; return 0; }; i=$((i + 2)) ;;
      -c)
        kv="${t[i+1]:-}"
        if [ "$builder" = 1 ] && [[ "$kv" =~ ^(user\.(name|email)|commit\.gpgsign)= ]]; then i=$((i + 2))
        else printf 'deny a team member sets no git config on the command line (git -c %s): one can redirect a push or run a command' "${kv%%=*}"; return 0; fi ;;
      --no-pager|-P|-p|--paginate|--no-optional-locks|--literal-pathspecs|--no-replace-objects) i=$((i + 1)) ;;
      --version|--help|-h) return 0 ;;
      -*) printf 'deny git %s is not a git option a team member uses (no --git-dir, --work-tree, --exec-path or other global options)' "$w"; return 0 ;;
      *) verb="$w"; i=$((i + 1)); break ;;
    esac
  done
  [ -n "$verb" ] || return 0
  args=("${t[@]:i}")
  for w in "${args[@]}"; do
    case "$w" in
      --upload-pack*|--receive-pack*|--exec|--exec=*|--output|--output=*|--open-files-in-pager*|-O|-O?*|--ext-diff|--textconv)
        printf 'deny git %s %s: a team member runs no git option that writes a file or runs a command' "$verb" "$w"; return 0 ;;
    esac
    [[ "$w" == -* ]] || pos+=("$w")
  done
  case "$_GUARD_GIT_READ" in *" $verb "*) kind=read ;; esac
  if [ -z "$kind" ]; then
    case "$_GUARD_GIT_BUILD" in *" $verb "*) kind=write ;; esac
  fi
  if [ -z "$kind" ]; then
    case "$verb" in
      branch|tag)
        kind=read listing=0
        for w in "${args[@]}"; do
          case "$verb:$w" in
            *:-d|*:-f|*:--delete|*:--force|*:--create-reflog) kind=write ;;
            branch:-D|branch:-m|branch:-M|branch:-c|branch:-C|branch:-u|branch:-t|branch:--move|branch:--copy|branch:--set-upstream-to*|branch:--unset-upstream|branch:--edit-description|branch:--track*) kind=write ;;
            tag:-a|tag:-s|tag:-u|tag:-m|tag:-F|tag:--annotate|tag:--sign) kind=write ;;
            *:-l|*:--list|*:--contains*|*:--no-contains*|*:--merged*|*:--no-merged*|*:--points-at*) listing=1 ;;
          esac
        done
        [ "${#pos[@]}" -eq 0 ] || [ "$listing" = 1 ] || kind=write ;;
      remote)
        if [ "${#pos[@]}" -eq 0 ] || [ "${pos[0]}" = show ] || [ "${pos[0]}" = get-url ]; then kind=read
        else printf 'deny a team member never changes a git remote (git remote %s)' "${pos[0]}"; return 0; fi ;;
      stash) case "${pos[0]:-push}" in list|show) kind=read ;; *) kind=write ;; esac ;;
      reflog) case "${pos[0]:-show}" in show|exists) kind=read ;; *) kind=write ;; esac ;;
      worktree)
        [ "${pos[0]:-}" = list ] || { printf 'deny a team member makes no git worktree (git worktree %s): cel agent start member made its own' "${pos[0]:-}"; return 0; }
        kind=read ;;
      symbolic-ref)
        [ "${#pos[@]}" -le 1 ] || { printf 'deny a team member moves no symbolic ref'; return 0; }
        kind=read ;;
      config)
        if [[ " ${args[*]} " =~ \ (--get|--get-all|--get-regexp|--get-urlmatch|--list|-l|--show-origin|--show-scope|--name-only)\  ]] \
           || [ "${pos[0]:-}" = get ] || [ "${pos[0]:-}" = list ]; then
          kind=read
        else
          key="${pos[0]:-}"; [ "$key" != set ] || key="${pos[1]:-}"
          if [ "$builder" = 1 ] && [[ "$key" =~ ^user\.(name|email)$ ]] \
             && ! [[ " ${args[*]} " =~ \ (--global|--system|--file|-f|--blob|--worktree|--unset|--unset-all|--rename-section|--remove-section|--add|--replace-all)\  ]]; then
            kind=write
          else
            printf 'deny a team member changes no git config but a builder'"'"'s own user.name/user.email (git config %s): remote, push, alias and url settings redirect a push' "${key:-?}"; return 0
          fi
        fi ;;
      push) kind=push ;;
      *) printf 'deny git %s is not a git verb a team member may run - an unknown verb may be an alias for anything' "$verb"; return 0 ;;
    esac
  fi
  [ "$kind" != read ] || return 0
  [ "$builder" = 1 ] || { printf 'deny a %s team member reads repositories and never writes one (git %s) - a builder does' "$_GM_ROLE" "$verb"; return 0; }
  # Where: every directory the command may run in (and -C from it).
  IFS=$'\t' read -r -a ds <<< "$2"
  for d in "${ds[@]}"; do
    if [ -n "$cdir" ]; then
      _guard_norm "$d" "$cdir" || { printf 'deny %s - and which checkout git -C %s names cannot be told' "$(_guard_member_where)" "$cdir"; return 0; }
      locs+=("$_GN")
    else
      [ "$d" != '?' ] || { printf 'deny %s - and which checkout this git runs in cannot be told (after cd)' "$(_guard_member_where)"; return 0; }
      locs+=("$d")
    fi
  done
  mapfile -t res < <(_guard_resolve "${locs[@]}")
  for d in "${res[@]}"; do
    case "$d" in
      "$_GM_WT/.git"|"$_GM_WT/.git/"*) printf 'deny %s - not its .git' "$(_guard_member_where)"; return 0 ;;
      "$_GM_WT"|"$_GM_WT/"*) ;;
      *) printf 'deny %s - git %s would run in %s' "$(_guard_member_where)" "$verb" "$d"; return 0 ;;
    esac
  done
  [ "$kind" != push ] || _guard_builder_push "${args[@]}"
}

# A BUILDER'S PUSH, the one shape: `git push [options] origin <refspec>...`,
# every refspec its own branch (B, B:B, HEAD:B, refs/heads/B). The remote is
# literally `origin`; a push with no refspec follows config and is refused.
_guard_builder_push() { # <push arguments...> -> deny <reason>, or nothing
  local b="$_GM_BRANCH" w r src dst remote="" n=0
  local why="a builder pushes only its own branch: git push origin $b (or HEAD:$b)"
  for w in "$@"; do
    case "$w" in
      -u|--set-upstream|-f|--force|--force-with-lease|--force-with-lease=*|--force-if-includes|-q|--quiet|-v|--verbose|-n|--dry-run|--no-verify|--atomic|--porcelain|--progress|--no-progress) ;;
      -*) [[ "$w" =~ ^-[ufqvn]+$ ]] || { printf 'deny %s - not %s' "$why" "$w"; return 0; } ;;
      *)
        if [ -z "$remote" ]; then
          remote="$w"
          [ "$remote" = origin ] || { printf 'deny %s - the remote is origin, not %s' "$why" "$w"; return 0; }
        else
          n=$((n + 1)); r="${w#+}"
          if [[ "$r" == *:* ]]; then src="${r%%:*}"; dst="${r#*:}"; else src="$r"; dst="$r"; fi
          case "$src" in HEAD|"$b"|"refs/heads/$b") ;; *) printf 'deny %s - not from %s' "$why" "${src:-nothing (a delete)}"; return 0 ;; esac
          case "$dst" in "$b"|"refs/heads/$b") ;; *) printf 'deny %s - not to %s' "$why" "$dst"; return 0 ;; esac
        fi ;;
    esac
  done
  [ -n "$remote" ] && [ "$n" -gt 0 ] \
    || printf 'deny %s - name the remote and the branch: a push without a refspec follows config' "$why"
}

_guard_member() { # <command> -> allow | deny <reason>
  local cmd="$1" i seg d
  _guard_member_scope || { printf '%s' "$_GUARD_MEMBER_NO_SCOPE"; return 0; }
  # Every member, whatever its role. (Rex controls: _guard_rex_writes, in
  # guard_classify, for members and reviewers alike.)
  if _guard_starts "$cmd" 'cel agent (start|restart|stop)' 'cel ws (up|down|reset)' 'cel team (start|add|retire|close|cap)' \
       'herdr agent (start|stop)' 'herdr worktree' 'herdr pane (close|split|send-text|send-keys|run)' 'herdr (tab|workspace) (create|close)'; then
    printf 'deny a team member starts and stops no agents or panes and runs no lead verb - ask the lead (cel team event %s <type> --to <lead>)' "$_GM_TEAM"
    return 0
  fi
  if _guard_starts "$cmd" 'cel (pr|here) (land|review)' 'cel afk' 'gh pr merge' 'gh api .*pulls/[0-9]+/merge' \
       'tea (pr|pulls|pull) (merge|m)' 'curl .*/pulls/[0-9]+/merge[^ ]*'; then
    printf 'deny a team member never merges, lands or records a PR verdict - the lead integrates and lands (cel pr land); report with cel team event|verdict %s' "$_GM_TEAM"
    return 0
  fi
  if _guard_forge_raw_write "$cmd" || _guard_gh_api_writes "$cmd" \
     || _guard_starts "$cmd" 'cel pr (open|close|ready)' 'cel ci rerun' 'gh pr (create|merge|close|ready|reopen|edit|review|comment)' \
          'gh issue (create|close|reopen|edit|comment|delete|transfer|lock|unlock|pin|unpin)' \
          'gh release (create|delete|edit|upload)' 'gh repo (create|delete|edit|fork|rename|archive|unarchive|sync)' \
          'gh run (rerun|cancel|delete)' 'gh workflow (run|enable|disable)'; then
    printf 'deny a team member writes to no forge - no PR, comment, review or API write; the lead opens and lands the integration PR, and members report with cel team event|verdict %s' "$_GM_TEAM"
    return 0
  fi
  # git reads its environment before its options: GIT_DIR, GIT_CONFIG_* and
  # the like would move a push or define an alias out of sight.
  if [[ "$cmd" =~ (^|[^A-Za-z0-9_])GIT_[A-Z0-9_]+= ]]; then
    printf 'deny a team member sets no GIT_* environment: it could point git at another repository or config'
    return 0
  fi
  _guard_walk "$cmd"
  for i in "${!_GW_SEG[@]}"; do
    seg="${_GW_SEG[i]}"
    case "$seg" in
      git|"git "*)
        d="$(_guard_member_git "$seg" "${_GW_DIRS[i]}")"
        [ -z "$d" ] || { printf '%s' "$d"; return 0; } ;;
    esac
    # Read-only roles: the cel verbs a member reports and previews with.
    [ "$_GM_ROLE" != builder ] || continue
    case "$seg" in cel|cel\ *) ;; *) continue ;; esac
    [[ "$seg" =~ ^cel\ (serve|inbox|fleet|version|services|help)(\ |$) \
    || "$seg" =~ ^cel\ backlog\ (list|show|search|next|help)(\ |$) \
    || "$seg" =~ ^cel\ box\ budget(\ |$) \
    || "$seg" =~ ^cel\ team\ (event|verdict|ack|status)(\ |$) \
    || "$seg" =~ ^cel\ repo\ (info|whoami)(\ |$) \
    || "$seg" =~ ^cel\ pr\ (view|checks|reviews|list)(\ |$) \
    || "$seg" =~ ^cel\ ci\ (list|view|logs|runners)(\ |$) \
    || "$seg" =~ ^cel\ decide\ (ask|list)(\ |$) \
    || "$seg" =~ ^cel\ learn\ list(\ |$) ]] && continue
    printf 'deny a %s team member runs only cel serve, inbox, box budget, fleet, forge reads, backlog reads, decide ask|list and cel team event|verdict|ack|status - not: %s' "$_GM_ROLE" "$seg"
    return 0
  done
  d="$(_guard_member_targets)"
  [ -z "$d" ] || { printf '%s' "$d"; return 0; }
  printf allow
}

# The native edit tools for a member: the same places a shell write may go,
# minus /tmp for a builder. A relative path is the pane's (_GUARD_CWD).
_guard_member_path() { # <file_path> -> allow | deny <reason>
  local p="$1" r
  _guard_member_scope || { printf '%s' "$_GUARD_MEMBER_NO_SCOPE"; return 0; }
  _guard_norm "${_GUARD_CWD:-$PWD}" "$p" || { printf 'deny %s - and where %s is cannot be told' "$(_guard_member_where)" "$p"; return 0; }
  for r in "$(_guard_resolve "$_GN")"; do
    _guard_member_may_write "$r" tool || { printf 'deny %s - not %s' "$(_guard_member_where)" "$p"; return 0; }
  done
  printf allow
}

# A REX COMMAND THAT IS NOT A READ. Team members and reviewers are windows in
# their product agent's Rex session (lib/rex.sh), so a Rex control that opens,
# closes, moves or types into a terminal would reach the lead's own window.
# The argv is parsed, not prefix-matched: global flags (-S/--server,
# -C/--client, --timeout, --color with a value; --autostart[=..], -v) are
# skipped wherever they stand before the verb, and the verb path must be one
# of the reads - ls/list, session|window|block ls|list|inspect, capture,
# `block call process`, actions, api list|describe, version, whoami, help.
# Everything else, an unknown flag before the verb and `rex api call` and
# `rex do` (which cannot be told apart from writes) included, is a write.
_guard_rex_writes() { # <command> -> 0 when a piece runs a non-read rex command
  local seg i n w verb sub pos
  local -a a
  while IFS= read -r seg || [ -n "$seg" ]; do
    read -ra a <<< "$seg"
    [ "${#a[@]}" -gt 0 ] && [ "${a[0]##*/}" = rex ] || continue
    n="${#a[@]}"; i=1
    while [ "$i" -lt "$n" ]; do
      case "${a[$i]}" in
        -S|--server|-C|--client|--timeout|--color) i=$((i + 2)) ;;
        --server=*|--client=*|--timeout=*|--color=*|--autostart|--autostart=*|-v|-vv|-vvv|--verbose) i=$((i + 1)) ;;
        -h|--help) continue 2 ;;
        -*) return 0 ;;
        *) break ;;
      esac
    done
    [ "$i" -lt "$n" ] || continue
    verb="${a[$i]}"; sub="${a[$((i + 1))]:-}"
    case "$verb" in
      ls|list|capture|actions|version|whoami|help) continue ;;
      session|window|block)
        case "$sub" in ls|list|inspect) continue ;; esac
        if [ "$verb $sub" = 'block call' ]; then
          # the method is the first positional after `call`
          pos=""; i=$((i + 2))
          while [ "$i" -lt "$n" ]; do
            w="${a[$i]}"
            case "$w" in
              -s|--session|-w|--window|-b|--block|-S|--server|-C|--client|--timeout|--color) i=$((i + 2)) ;;
              -*) i=$((i + 1)) ;;
              *) pos="$w"; break ;;
            esac
          done
          [ "$pos" != process ] || continue
        fi
        return 0 ;;
      api) case "$sub" in list|ls|describe) continue ;; esac; return 0 ;;
      *) return 0 ;;
    esac
  done < <(_guard_segments "$1")
  return 1
}

# ── reviewers (CEL_ROLE=reviewer; lib/run.sh `cel agent start reviewer`) ──────────────
# A REVIEWER JUDGES; IT CHANGES NOTHING IT JUDGES. Every CEL_ROLE=reviewer -
# the plain reviewer, an extra one (--focus) and a QA agent (--qa) alike -
# reads, records its own verdict (cel pr review binds --by to its own
# mailbox), mails (cel inbox), comments (gh pr comment, gh pr review
# --comment), runs the change (cel serve preview, cel serve, a browser) and moves
# its own checkout to the PR's current head (cel review sync - git checkout
# and switch stay refused). Its product's agent does everything else. So
# git, cel and gh are ALLOWLISTS for it, judged per piece that runs them (a
# review message that mentions `git push` is mail); herdr's writes and any
# forge write by hand are refused.

# git: every global option stripped, then a read verb. Refused outright: the
# global options that run commands (-c, --config-env, --exec-path, and
# -p/--paginate, which runs the pager) and those that point git at another
# repository, whose config could run programs (--git-dir, --work-tree,
# --namespace, and -C to anywhere but the reviewer's own checkout,
# CEL_REVIEW_CHECKOUT from its launch, spelled as an absolute or ~ path).
# `fetch` only into remote-tracking refs: no refspec with a colon or a +, no
# --force, no --recurse-submodules (git in each submodule, with its config).
# A reviewer needs no checkout of its own: cel agent start reviewer makes its
# detached checkout before it starts.
#
# A READ VERB'S FLAGS CAN STILL WRITE OR RUN, so these are refused on every
# verb (from each verb's `git <verb> -h` and man page):
#   --output=<file>            diff/log/show/range-diff write the diff to a file
#   --ext-diff                 runs the external diff program
#   --textconv                 runs a textconv filter (diff, log, show, blame,
#                              grep, cat-file; diff/log/show's default stays)
#   --filters                  cat-file runs the clean/smudge filters
#   --open-files-in-pager, -O  grep runs a pager or editor (diff's -O<orderfile>
#                              only reads, and stays)
#   --show-signature           log/show run gpg
#   --upload-pack              fetch runs that program
#   --set-upstream             fetch writes branch config
#   --help, help <topic>       run man, info or a browser (-h prints usage)
# In every spelling: `--opt x` and `--opt=x`, a quoted or backslashed token,
# any abbreviation (parse-options takes unique prefixes: fetch --upl, cat-file
# --textc), and grep's -O clustered (-iO, -Ovim, -O vim). An abbreviation
# that is exactly another, harmless option (--text, --filter) stays. Paths
# after `--` are not flags.
_GUARD_REVIEWER_GIT_RUNS=' output ext-diff textconv filters open-files-in-pager show-signature upload-pack set-upstream help '
_guard_reviewer_git() { # <segment> -> 0 when allowed
  local -a t; read -r -a t <<<"$1"
  local i=1 n=${#t[@]} a k verb name
  for k in "${!t[@]}"; do t[k]="${t[k]//[\'\"\\]/}"; done
  while [ "$i" -lt "$n" ]; do
    case "${t[i]}" in
      -c|-c?*|--config-env|--config-env=*|--exec-path|--exec-path=*|-p|--paginate|--help) return 1 ;;
      --git-dir|--git-dir=*|--work-tree|--work-tree=*|--namespace|--namespace=*) return 1 ;;
      -C)
        [ -n "${CEL_REVIEW_CHECKOUT:-}" ] && [[ "${t[i+1]:-}" == [/~]* ]] || return 1
        _guard_norm / "${t[i+1]}" || return 1
        name="$_GN"; _guard_norm / "$CEL_REVIEW_CHECKOUT" || return 1
        [ "$name" = "$_GN" ] || return 1
        i=$((i + 2)) ;;
      --super-prefix) i=$((i + 2)) ;;
      --version|-h|-v) return 0 ;;
      -*) i=$((i + 1)) ;;
      *) break ;;
    esac
  done
  [ "$i" -lt "$n" ] || return 0
  verb="${t[i]}"
  case "$verb" in
    diff|log|show|status|rev-parse|ls-files|ls-tree|cat-file|blame|grep|merge-base|describe|range-diff|for-each-ref|show-ref|shortlog|rev-list|name-rev|version|fetch) ;;
    help)
      for a in "${t[@]:i+1}"; do
        case "$a" in -a|--all|-g|--guides) ;; *) return 1 ;; esac
      done
      return 0 ;;
    *) return 1 ;;
  esac
  for a in "${t[@]:i+1}"; do
    case "$a" in
      --) break ;;
      --text|--filter|--filter=*) ;;
      --?*)
        name="${a#--}"; name="${name%%=*}"; name="${name//[^A-Za-z-]/_}"
        [[ "$_GUARD_REVIEWER_GIT_RUNS" =~ \ ${name}[A-Za-z-]*\  ]] && return 1
        if [ "$verb" = fetch ] && [[ ' recurse-submodules recurse-submodules-default ' =~ \ ${name}[A-Za-z-]*\  ]]; then return 1; fi ;;
      -[!-]*)
        if [ "$verb" = grep ] && [[ "$a" == *O* ]]; then return 1; fi ;;
    esac
    if [ "$verb" = fetch ]; then
      case "$a" in *:*|+*|-f|--force|--refmap*) return 1 ;; esac
    fi
  done
  return 0
}

# A REVIEWER'S GIT COMMAND IS TAKEN LITERALLY. The rules above read the words
# as written; the shell may make others of them. So in a piece of the line
# that runs git: no `$` (a variable, $(...), $'...', $"..."), no backquote,
# no brace expansion ({a,b}, {a..b}) and no unquoted glob (* ? [) before a
# `--` (a PR can commit a file named --output=x) - and nothing in front of
# git that changes its environment: no VAR= assignment, no env, command,
# exec, sudo or doas. Pieces are split at ; & | ( ) and newlines, quotes
# included, which errs towards deny (_guard_reviewer_pieces). Sets _GRG to
# the piece refused.
_guard_reviewer_pieces() { # <command> -> _GRP_RAW[i], and _GRP_NORM[i] its normalised verb
  local s="${1//[;&|()]/$'\n'}"
  mapfile -t _GRP_RAW <<<"$s"
  mapfile -t _GRP_NORM < <(printf '%s\n' "${_GRP_RAW[@]}" | _guard_normalise)
}
_guard_reviewer_git_unliteral() { # (after _guard_reviewer_pieces) -> 0 when a git piece is not literal
  local i p w b
  local -a t
  for i in "${!_GRP_RAW[@]}"; do
    case "${_GRP_NORM[i]-}" in git|git\ *) ;; *) continue ;; esac
    p="${_GRP_RAW[i]}"; _GRG="$p"
    read -r -a t <<<"${p//[\'\"\\]/ }"
    for w in "${t[@]}"; do
      b="${w##*/}"
      [ "$b" != git ] || break
      [[ ! "$w" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || return 0
      case "$b" in env|command|exec|sudo|doas) return 0 ;; esac
    done
    _guard_word_expands "$p" && return 0
  done
  return 1
}
_guard_word_expands() { # <one command> -> 0 when the shell would expand one of its words
  local p="$1" i c q="" w="" dd=0
  [[ "$p" == *'$'* || "$p" == *'`'* ]] && return 0
  [[ "$p" =~ \{[^}]*(,|\.\.)[^}]*\} ]] && return 0
  for ((i = 0; i < ${#p}; i++)); do
    c="${p:i:1}"
    if [ -n "$q" ]; then [ "$c" != "$q" ] || q=""; continue; fi
    case "$c" in
      \'|\") q="$c" ;;
      \\) i=$((i + 1)); w="${w}x" ;;
      ' '|$'\t') [ "$w" != -- ] || dd=1; w="" ;;
      '*'|'?'|'[') [ "$dd" = 1 ] || return 0; w="$w$c" ;;
      *) w="$w$c" ;;
    esac
  done
  return 1
}
# NOR DOES IT CHANGE GIT'S ENVIRONMENT FOR LATER: its shell may persist
# between commands, so a piece (other than a cel or gh command, whose text is
# mail or a comment) that sets, exports, declares, reads into or unsets a
# GIT_* or PAGER variable, or a variable whose name is an expansion
# (_guard_env_name_expansion), is refused. The launch pins them (lib/run.sh
# _run_reviewer_git_env).
_GUARD_REVIEWER_ENV='GIT_[A-Za-z0-9_]*|PAGER'
_guard_reviewer_env_tamper() { # (after _guard_reviewer_pieces) -> 0 when a piece does
  local i p re1 re2
  re1='(^|[^A-Za-z0-9_])('"$_GUARD_REVIEWER_ENV"')='
  re2='(^|[[:space:]`])(export|declare|typeset|local|readonly|unset|env|read|mapfile|readarray|printf)[[:space:]](.*[^A-Za-z0-9_$])?('"$_GUARD_REVIEWER_ENV"')([^A-Za-z0-9_]|$)'
  for i in "${!_GRP_RAW[@]}"; do
    case "${_GRP_NORM[i]-}" in cel|cel\ *|gh|gh\ *) continue ;; esac
    p="${_GRP_RAW[i]}"
    if [[ "$p" =~ $re1 ]] || [[ "$p" =~ $re2 ]] || _guard_env_name_expansion "$p"; then return 0; fi
  done
  return 1
}
_GUARD_REVIEWER_CEL='^cel$|^cel (help|version|status|fleet|profiles|people)( |$)|^cel box budget( |$)|^cel pr (review|approvals)( |$)|^cel review sync$|^cel inbox( |$)|^cel serve preview( |$)|^cel serve (list|start|stop)( |$)|^cel (pr (view|checks|reviews|list)|ci (list|view|logs|runners)|repo (info|whoami))( |$)|^cel (decide|learn) list( |$)|^cel agent list( --json)?$'
_GUARD_REVIEWER_GH='^gh$|^gh (help|version|status|search|browse|auth status|api|pr (view|diff|checks|list|status|comment|review)|issue (view|list|comment)|run (view|list|watch)|repo view)( |$)'
# A REVIEWER RUNS THE PR'S CARGO CHECKS IN THE BOX'S BUILD SLOT, from its own
# checkout (CEL_REVIEW_CHECKOUT, or below it) and into the cargo target its
# launch set (lib/run.sh _run_reviewer_cargo_target), through its own `cargo`
# (tools/reviewers/bin/cargo, which keeps another PR's crates out of the
# build): `cel box build-slot [--] cargo test|clippy|fmt --check`. Nothing else
# runs in the slot. The PR shapes the checkout, so:
#   - every word of the cel command and of each cd in its line is literal: no
#     quote, backslash, glob, tilde, brace, $ or backquote (a `*` would pick
#     up a file the PR named --target-dir=..., a `--tar\get-dir` would pass a
#     check of the word as written), and nothing in front of cel;
#   - where it runs and the manifest are judged by the REAL filesystem path
#     (realpath -e, both for bash's logical cd and for cd -P), so a symlink
#     the PR commits leads nowhere outside the checkout;
#   - no target folder, config, unstable flag, -C or toolchain (a short
#     option cluster holding Z or C included); at most one --manifest-path,
#     with a value inside the checkout;
#   - nothing that rewrites the PR's files: no clippy --fix (or the flags
#     that come with it), after its `--` only lint levels; fmt is `--check`
#     with -p/--package/--all and nothing else, no `--`.
# ACCEPTED, NOT SANDBOXED: cargo still runs the PR's own code as the reviewer -
# its build scripts, proc macros and tests, and its .cargo/config.toml
# (runner, rustc-wrapper, rustflags, env, even target-dir, and an alias that
# turns `clippy` or `fmt` into another command). A reviewer already runs the
# PR's shell code through tests/run.sh; this rule keeps the reviewer's own
# command from reaching further, it is not a jail for the PR.
# Sets _GRS to the command refused.
_guard_reviewer_slots() { # <command> -> 0 when every `cel box build-slot` in it (its old name, `cel build-slot`, normalised to it) is one a reviewer may run
  local i n seg w co l p
  local -a t lg ph nlg nph
  _GRS=""
  _guard_reviewer_pieces "$1"
  for i in "${!_GRP_RAW[@]}"; do
    case "${_GRP_NORM[i]-}" in
      "cel box build-slot"|"cel box build-slot "*)
        _GRS="${_GRP_RAW[i]}"
        [[ "$_GRS" =~ ^[[:space:]]*([^[:space:]]*/)?cel[[:space:]] ]] && _guard_slot_literal "$_GRS" || return 1 ;;
      cd|"cd "*|pushd|"pushd "*|popd|"popd "*)
        _GRS="${_GRP_RAW[i]}"
        _guard_slot_literal "$_GRS" || return 1 ;;
    esac
  done
  [ -n "${CEL_REVIEW_CHECKOUT:-}" ] && co="$(realpath -e -- "$CEL_REVIEW_CHECKOUT" 2>/dev/null)" || return 1
  # every directory the command may run in, as bash names it and as it is
  lg=("${_GUARD_CWD:-$PWD}"); ph=("$(realpath -e -- "${lg[0]}" 2>/dev/null || printf '?')")
  while IFS= read -r seg || [ -n "$seg" ]; do
    case "$seg" in
      cd|"cd "*|pushd|"pushd "*|popd|"popd "*)
        read -r -a t <<<"$seg"
        w="${t[1]:-}"; case "$w" in -[LPe@]) w="${t[2]:-}" ;; esac
        [ "${t[0]}" != popd ] || w=""
        nlg=() nph=()
        for n in "${!lg[@]}"; do
          if [ -z "$w" ] || [ "$w" = - ] || [ "${ph[n]}" = '?' ] || ! _guard_norm "${lg[n]}" "$w"; then
            nlg+=('?'); nph+=('?'); continue
          fi
          l="$_GN"
          case "$w" in /*) p="$w" ;; *) p="${ph[n]}/$w" ;; esac
          nlg+=("$l" "$l"); nph+=("$(realpath -e -- "$l" 2>/dev/null || printf '?')" "$(realpath -e -- "$p" 2>/dev/null || printf '?')")
        done
        lg+=("${nlg[@]}"); ph+=("${nph[@]}") ;;
      "cel box build-slot"|"cel box build-slot "*)
        _GRS="$seg"
        _guard_reviewer_slot "$seg" "$co" "${ph[@]}" || return 1 ;;
    esac
  done < <(_guard_segments "$(printf '%s' "$1" | sed -E 's/[0-9]*>&[0-9-]+/ /g; s/\|&/|/g; s/&>/>/g')")
}
_guard_slot_literal() { # <one command, as written> -> 0 when the shell reads its words as written
  case "$1" in *\\*|*\'*|*\"*|*\**|*\?*|*\[*|*\]*|*\~*|*\{*|*\}*|*\$*|*\`*) return 1 ;; esac
}
_guard_reviewer_slot() { # <command> <checkout, real> <real directory it may run in...> -> 0 when allowed
  local a d p sub mp="" mps=0 check=0 dd=0 i=3 k co="$2"
  local -a t args=()
  read -r -a t <<<"$1"; shift 2   # cel box build-slot [--] cargo ...
  for d in "$@"; do _guard_slot_inside "$co" "$d" || return 1; done
  [ "${t[i]:-}" != -- ] || i=4
  [ "${t[i]:-}" = cargo ] || return 1
  sub="${t[i+1]:-}"
  # the command's own words, without its redirections (a reviewer may write notes)
  for ((k = i + 2; k < ${#t[@]}; k++)); do
    case "${t[k]}" in
      *[\<\>]) k=$((k + 1)) ;;
      *[\<\>]*) ;;
      *) args+=("${t[k]}") ;;
    esac
  done
  case "$sub" in
    fmt)
      for ((k = 0; k < ${#args[@]}; k++)); do
        case "${args[k]}" in
          --check) check=1 ;;
          --all|--package=?*|-p?*) ;;
          -p|--package) k=$((k + 1)); [[ -n "${args[k]:-}" && "${args[k]}" != -* ]] || return 1 ;;
          *) return 1 ;;
        esac
      done
      [ "$check" = 1 ]; return ;;
    test|clippy) ;;
    *) return 1 ;;
  esac
  for ((k = 0; k < ${#args[@]}; k++)); do
    a="${args[k]}"
    case "$a" in --fix|--fix=*|--allow-dirty|--allow-staged|--allow-no-vcs|--broken-code) return 1 ;; esac
    if [ "$a" = -- ]; then dd=1; continue; fi
    if [ "$dd" = 1 ]; then
      # after clippy's --, lint levels only; after test's, the harness's own
      [ "$sub" = clippy ] || continue
      case "$a" in
        -[DWAF]) k=$((k + 1)); [[ "${args[k]:-}" =~ ^[A-Za-z_:-]+$ ]] || return 1 ;;
        -[DWAF][A-Za-z_:-]*|--cap-lints=*) ;;
        *) return 1 ;;
      esac
      continue
    fi
    case "$a" in
      --manifest-path) mps=$((mps + 1)); k=$((k + 1)); mp="${args[k]:-}"; [[ -n "$mp" && "$mp" != -* ]] || return 1 ;;
      --manifest-path=*) mps=$((mps + 1)); mp="${a#*=}"; [ -n "$mp" ] || return 1 ;;
      --target-dir|--target-dir=*|--config|--config=*|-Z*|-C*|-[!-]*[ZC]*|+*) return 1 ;;
    esac
  done
  [ "$mps" -le 1 ] || return 1
  [ -n "$mp" ] || return 0
  for d in "$@"; do
    case "$mp" in /*) p="$mp" ;; *) p="$d/$mp" ;; esac
    _guard_slot_inside "$co" "$(realpath -e -- "$p" 2>/dev/null || printf '?')" || return 1
  done
}
_guard_slot_inside() { # <checkout, real> <real path, or ?> -> 0 when the path is in the checkout
  [ "$2" != '?' ] || return 1
  case "$2/" in "$1"/*) return 0 ;; esac
  return 1
}
_guard_reviewer() { # <command> -> allow | deny <reason>
  local seg _GRG="" _GRS=""
  local -a _GRP_RAW=() _GRP_NORM=()
  if [[ "$1" == *build-slot* ]] && ! _guard_reviewer_slots "$1"; then
    printf 'deny a reviewer runs in the build slot only `cel box build-slot -- cargo test|clippy|fmt --check`, from its own checkout or below it and into the cargo target its launch set - no other command, no fmt that rewrites files, no directory, manifest, target folder, config or toolchain from elsewhere, and nothing in front of cel or expanded by the shell: %s' "$_GRS"
    return 0
  fi
  if _guard_forge_raw_write "$1" || _guard_gh_api_writes "$1"; then
    printf 'deny a reviewer changes no forge state by hand - it records its own verdict (cel pr review) and reports to the product'"'"'s agent'
    return 0
  fi
  # The two checks below fork once, and only for a line that could fail them.
  if [[ "$1" == *git* || "$1" == *GIT_* || "$1" == *PAGER* || "$1" == *'$'* || "$1" == *'`'* ]]; then
    _guard_reviewer_pieces "$1"
    if _guard_reviewer_env_tamper; then
      printf 'deny a reviewer sets, exports, reads into and unsets no GIT_* or PAGER variable, nor one whose name is an expansion - git reads them before its options, and the reviewer'"'"'s launch fixes them'
      return 0
    fi
    if _guard_reviewer_git_unliteral; then
      printf 'deny a reviewer'"'"'s git command is taken literally: no $, backquote, brace expansion or unquoted glob before --, and no VAR= or env/command/exec/sudo in front of git - spell the words out: %s' "$_GRG"
      return 0
    fi
  fi
  while IFS= read -r seg || [ -n "$seg" ]; do
    case "$seg" in
      git|git\ *)
        _guard_reviewer_git "$seg" || { printf 'deny a reviewer runs read-only git (diff, log, show, status, rev-parse, ls-files, cat-file, blame, grep, merge-base, describe, fetch into remote-tracking refs), and none of the flags that write a file, run a program or pager, change config or point git at another repository (--output, --ext-diff, --textconv, --filters, grep -O/--open-files-in-pager, --show-signature, -p/--paginate, --help, --upload-pack, --set-upstream, fetch --recurse-submodules, -c, --git-dir, --work-tree, --namespace, -C outside its own checkout) - it writes no repository and judges the PR as pushed: %s' "$seg"; return 0; } ;;
      "cel box build-slot"|"cel box build-slot "*) ;; # checked above (_guard_reviewer_slots)
      cel|cel\ *)
        [[ "$seg" =~ $_GUARD_REVIEWER_CEL ]] || { printf 'deny a reviewer runs only cel pr review|approvals, review sync, inbox, preview, serve list|start|stop, forge reads, fleet, status, profiles, box budget, people, decide|learn list, help and its cargo checks in the build slot (cel box build-slot -- cargo test|clippy|fmt --check) - the product'"'"'s agent does the rest: %s' "$seg"; return 0; } ;;
      gh\ *)
        [[ "$seg" =~ $_GUARD_REVIEWER_GH ]] || { printf 'deny a reviewer runs only gh reads, gh pr comment and gh pr review --comment - merging, closing, editing and checking out are the product'"'"'s agent'"'"'s: %s' "$seg"; return 0; } ;;
      herdr\ *)
        if [[ "$seg" =~ ^herdr\ (agent\ (start|stop|prompt|focus)|worktree|pane\ (close|split|send-text|send-keys|run)|(tab|workspace)\ (create|close))(\ |$) ]]; then
          printf 'deny a reviewer starts, stops and types into no agents or panes - ask the product'"'"'s agent'; return 0
        fi ;;
    esac
  done < <(_guard_segments "$1")
  printf allow
}

guard_classify() { # <role> <command>
  local role="$1" raw="$2" code cmd pcmd xg="" hr
  # The commands the line runs, one per line, as bash reads it (_guard_lines),
  # with each cel message or note argument blanked (_guard_data_blank): every
  # rule that looks for a COMMAND, or for a CEL_* assignment, reads this. The
  # tripwires that look for a NAME anywhere in the text - the forge token, the
  # suite's environment, a team launch token, the sandbox state - read every
  # character of it as written, heredoc bodies included. The lib-file rules
  # (lib/forge.sh, lib/qa-record.sh) read the commands a line runs (_guard_lib_call).
  _GUARD_GM=()   # what a glob matches is read afresh for each line
  _GRO_MEMO=(); _GRO_DEPTH=0; _GRO_CAPS=0; _GRO_TRIPTEXT=""
  _GFP_SET=""    # and so is what the folder check works out (_guard_folder_prep): the home, the directory may have changed
  code="$(_guard_data_blank "$raw")"
  cmd="$(_guard_lines "$code")"
  # the same commands with each extended glob's group kept in its word, for
  # the rules that read where a spelt-out word points (_guard_extglob_protect)
  pcmd="$cmd"
  if [[ "$code" =~ [@?*+!]\( ]]; then _guard_extglob_protect "$code"; xg="$_GXP"; pcmd="$(_guard_lines "$xg")"; fi
  # Every role, `other` included (a reviewer stands outside any workspace).
  if _guard_folder _guard_names_forge_token _guard_names_forge_token "$raw" "$pcmd"; then printf '%s' "$_GUARD_TOKEN_DENY"; return 0; fi
  if _guard_folder _guard_hermes_token_reach _guard_names_hermes_token "$raw" "$pcmd"; then printf '%s' "$_GUARD_HERMES_TOKEN_DENY"; return 0; fi
  if _guard_folder _guard_names_hermes_home _guard_names_hermes_home "$raw" "$pcmd"; then printf '%s' "$_GUARD_HERMES_HOME_DENY"; return 0; fi
  if _guard_forge_verdict "$code"; then printf '%s' "$_GUARD_FORGE_VERDICT_DENY"; return 0; fi
  if _guard_gh_alias_write "$cmd"; then printf '%s' "$_GUARD_GH_ALIAS_DENY"; return 0; fi
  if _guard_forge_lib "$raw"; then printf '%s' "$_GUARD_FORGE_LIB_DENY"; return 0; fi
  if _guard_qa_record_lib "$raw"; then printf '%s' "$_GUARD_QA_RECORD_LIB_DENY"; return 0; fi
  if _guard_cel_env_tamper "$code"; then printf '%s' "$_GUARD_CEL_ENV_DENY"; return 0; fi
  if _guard_cel_sandbox_owner "$cmd"; then printf '%s' "$_GUARD_SANDBOX_OWNER_DENY"; return 0; fi
  if _guard_cel_sandbox_correct_stop "$cmd"; then printf '%s' "$_GUARD_SANDBOX_CORRECT_STOP_DENY"; return 0; fi
  if hr="$(_guard_cel_sandbox_host_repo "$cmd")"; then printf 'deny cel sandbox %s %s' "$hr" "$_GUARD_SANDBOX_HOST_REPO_DENY"; return 0; fi
  if _guard_cel_sandbox_shed "$code" "$cmd"; then printf '%s' "$_GUARD_SANDBOX_SHED_DENY"; return 0; fi
  if _guard_suite_tamper "$raw"; then printf '%s' "$_GUARD_SUITE_TAMPER_DENY"; return 0; fi
  if _guard_gateway_rotate "$cmd"; then printf '%s' "$_GUARD_GATEWAY_ROTATE_DENY"; return 0; fi
  if _guard_gateway_pools "$cmd"; then printf '%s' "$_GUARD_GATEWAY_POOLS_DENY"; return 0; fi
  if _guard_gateway_account "$cmd"; then printf '%s' "$_GUARD_GATEWAY_ACCOUNT_DENY"; return 0; fi
  # an extended glob group read as pieces, where a link could hide
  if [ -n "$xg" ] && _guard_extglob_unread "$xg"; then printf '%s' "$_GUARD_EXTGLOB_UNREAD_DENY"; return 0; fi
  # a glob too big to follow, where a link to a host-only folder could hide
  if [[ "$raw" == *[*?[]* || "$raw" =~ [@+!]\( ]]; then
    _GUARD_GLOB_PAST=0; _guard_spell "$pcmd"
    if _guard_cmd_reaches _guard_none "$raw" || { [ "$_GSP" != "$pcmd" ] && _guard_cmd_reaches _guard_none "$_GSP"; }; then
      printf '%s' "$_GUARD_GLOB_BOUND_DENY"; return 0
    fi
  fi
  if _guard_folder _guard_cmd_reaches_launch _guard_names_launch_token "$raw" "$pcmd"; then printf '%s' "$_GUARD_LAUNCH_TOKEN_DENY"; return 0; fi
  # a glob that reaches the bridge is the bridge's, though spelt out it could reach the sandbox too (cel/*/token names a token)
  if _guard_bridge_glob "$raw" "$pcmd"; then _guard_bridge_refusal; return 0; fi
  if _guard_folder _guard_cmd_reaches_sandbox _guard_names_sandbox_state "$raw" "$pcmd"; then printf '%s' "$_GUARD_SANDBOX_DENY"; return 0; fi
  if _guard_folder _guard_cmd_reaches_qa_state _guard_names_qa_state "$raw" "$pcmd"; then printf '%s' "$_GUARD_QA_STATE_DENY"; return 0; fi
  if _guard_folder _guard_cmd_reaches_bridge _guard_names_bridge_state "$raw" "$pcmd"; then _guard_bridge_refusal; return 0; fi
  if _guard_folder _guard_cmd_reaches_a2a _guard_names_a2a_state "$raw" "$pcmd"; then printf '%s' "$_GUARD_A2A_DENY"; return 0; fi
  if _guard_folder _guard_cmd_reaches_step_keys _guard_names_step_keys "$raw" "$pcmd"; then printf '%s' "$_GUARD_STEP_KEYS_DENY"; return 0; fi
  if _guard_shared_job_reaches "$code" "$pcmd"; then printf '%s' "$_GUARD_SHARED_JOB_DENY"; return 0; fi
  if _guard_a2a_verb "$cmd"; then printf '%s' "$_GUARD_A2A_VERB_DENY"; return 0; fi
  if _guard_folder _guard_backlog_write _guard_none "$cmd" "$cmd"; then printf '%s' "$_GUARD_BACKLOG_DENY"; return 0; fi
  if _guard_folder _guard_ws_local_write _guard_none "$cmd" "$cmd"; then printf '%s' "$_GUARD_WS_LOCAL_DENY"; return 0; fi
  if _guard_folder _guard_checkpoint_write _guard_none "$cmd" "$cmd"; then printf '%s' "$_GUARD_CHECKPOINT_DENY"; return 0; fi
  if _guard_folder _guard_pipelines_write _guard_none "$cmd" "$cmd"; then printf '%s' "$_GUARD_PIPELINES_DENY"; return 0; fi
  if _guard_folder _guard_retire_write _guard_none "$cmd" "$cmd"; then printf '%s' "$_GUARD_RETIRE_DENY"; return 0; fi
  if _guard_folder _guard_runs_write _guard_none "$cmd" "$cmd"; then printf '%s' "$_GUARD_RUNS_DENY"; return 0; fi
  [[ "$cmd" != *git* ]] || _guard_ro_trip_text "$cmd"
  if _guard_folder _guard_read_only_write _guard_none "$raw" "$code" || _guard_read_only_final "$code"; then
    case "$_GUARD_RO_REPO" in
      '?') printf 'deny the guard cannot tell which repo this command writes to, and this workspace has a repo it only reads - nothing ran' ;;
      '?'*) printf 'deny %s' "${_GUARD_RO_REPO#?}" ;;
      *$'\x1d'*) printf "$_GUARD_READ_ONLY_DENY" "${_GUARD_RO_REPO%%$'\x1d'*}"; printf "$_GUARD_RO_ROUTE_NOTE" "${_GUARD_RO_REPO#*$'\x1d'}" "${_GUARD_RO_REPO%%$'\x1d'*}" ;;
      *$'\x1e') printf "$_GUARD_READ_ONLY_DENY" "${_GUARD_RO_REPO%$'\x1e'}"; printf "$_GUARD_RO_REPOINT_NOTE" "${_GUARD_RO_REPO%$'\x1e'}" ;;
      *$'\x1c') printf "$_GUARD_READ_ONLY_DENY" "${_GUARD_RO_REPO%$'\x1c'}"; printf "$_GUARD_RO_ELSEWHERE_NOTE" "${_GUARD_RO_REPO%$'\x1c'}" "${_GUARD_RO_REPO%$'\x1c'}" ;;
      *) printf "$_GUARD_READ_ONLY_DENY" "$_GUARD_RO_REPO" ;;
    esac
    return 0
  fi
  if _guard_folder _guard_shared_write _guard_none "$cmd" "$cmd"; then printf '%s' "$_GUARD_SHARED_DENY"; return 0; fi
  local _bv; _bv="$(_guard_backlog_verb "$role" "$cmd")"
  if [ -n "$_bv" ]; then printf '%s' "$_bv"; return 0; fi
  if _guard_reads_proc_env "$raw"; then printf '%s' "$_GUARD_PROC_ENV_DENY"; return 0; fi
  if _guard_decide_bridge_run "$cmd"; then printf '%s' "$_GUARD_BRIDGE_RUN_DENY"; return 0; fi
  # cel team add's launcher is not a door any agent opens by hand - `other`
  # (a reviewer) included: a member is added, and admitted against the box
  # budget, by `cel team add`.
  if _guard_starts "$cmd" 'cel agent (start|restart) member'; then
    printf 'deny cel agent start member is cel team add'"'"'s internal launcher - add a member with: cel team add <feature> <role> [--focus f] [--repo r]'
    return 0
  fi
  # AN OWNER QUESTION IS ANSWERED BY A PERSON: no builder or coordinator
  # answers or drops one (cel decide refuses any agent too). Core is not
  # listed: it relays the owner's word on an unrouted question.
  if { [[ " solo orchestrator root member " == *" $role "* ]] || [ "${CEL_ROLE:-}" = lead ]; } \
    && _guard_starts "$cmd" 'cel decide (answer|drop|defer|return)'; then
    printf 'deny an agent does not answer or drop an owner question (nor defer or bring one back) - a person does (cel decide answer|drop|defer|return, or the dashboard); withdraw your own with cel decide withdraw <id> --why <text>'
    return 0
  fi
  if _guard_decide_person_only "$role" "$cmd" "$raw"; then return 0; fi
  if _guard_pipeline_owner "$role" "$cmd" "$raw"; then return 0; fi
  if _guard_skills_owner "$role" "$cmd" "$raw"; then return 0; fi
  if _guard_settings_owner "$role" "$cmd" "$raw"; then return 0; fi
  if _guard_subagents_owner "$role" "$cmd" "$raw"; then return 0; fi
  if _guard_accounts_owner "$role" "$cmd" "$raw"; then return 0; fi
  if _guard_shared_owner "$role" "$cmd" "$raw"; then return 0; fi
  if _guard_bots_owner "$role" "$cmd" "$raw"; then return 0; fi
  if _guard_inbox_for "$role" "$cmd"; then return 0; fi
  # `cel store import|export|switch|back|reconcile|copy|restore` move mail (cel store, docs/inbox.md):
  # core and the owner run them. An agent does not; reading the store (cel store verify, cel inbox export|cursors|workspaces) is open.
  if [ "$role" != core ] && [ "$role" != other ] && _guard_store_move "$cmd"; then
    printf '%s' "$_GUARD_STORE_MOVE_DENY"; return 0
  fi
  if _guard_rex_upgrade_force "$role" "$cmd"; then printf '%s' "$_GUARD_REX_FORCE_DENY"; return 0; fi
  # A REGROUP MOVES EVERY PRODUCT'S AGENTS BETWEEN REX SESSIONS (cel agent regroup,
  # lib/rex.sh): core and the owner run it; a product agent or the root may only plan it.
  if [ "$role" != core ] && [ "$role" != other ] && _guard_regroup_real "$cmd"; then
    printf 'deny moving every product'"'"'s agents between Rex sessions is core'"'"'s, or the owner'"'"'s from his own terminal - a product agent may only plan it: cel agent regroup --dry-run'
    return 0
  fi
  # A member or a reviewer (by role, or by its launch's CEL_ROLE, whatever
  # directory it stands in) shares its product agent's Rex session.
  if { [ "$role" = member ] || [ "${CEL_ROLE:-}" = member ] || [ "${CEL_ROLE:-}" = reviewer ]; } && _guard_rex_writes "$cmd"; then
    printf 'deny a team member or reviewer is a window in its product agent'"'"'s Rex session: it runs only read-only rex commands (ls, inspect, capture, block call process) - ask the product agent'
    return 0
  fi
  # A reviewer is judged by its launch role alone, wherever it stands: a
  # reviewer pane under a workspace is not that workspace's root.
  if [ "${CEL_ROLE:-}" = reviewer ]; then _guard_reviewer "$cmd"; return 0; fi
  # A product's lead likewise, by its launch role wherever it stands.
  if [ "$role" = lead ] || [ "${CEL_ROLE:-}" = lead ]; then _guard_lead "$cmd"; return 0; fi
  # A REVIEWER'S CHECKOUT IS MOVED BY ITS REVIEWER ALONE (lib/review.sh): no
  # other role runs `cel review`, wherever it stands.
  # KNOWN GAP: this matches the command as written, so a non-reviewer that
  # reaches cel another way - `bash -c 'cel review sync'`, `command cel review
  # sync`, a path to bin/cel - is not refused here. That is not the control:
  # review_sync itself refuses unless CEL_ROLE=reviewer and the cwd is the
  # checkout CEL_REVIEW_CHECKOUT names, and no agent's line may set either
  # (_guard_cel_env_tamper). This rule only turns a doomed call into a
  # refusal with a reason.
  if _guard_starts "$cmd" 'cel review'; then
    printf 'deny cel review sync is a PR reviewer'"'"'s own, run in the checkout cel agent start reviewer made for it - ask the PR'"'"'s reviewer to re-review'
    return 0
  fi
  if [ "$role" = core ]; then
    local cd; cd="$(_guard_core "$cmd")"
    [ -z "$cd" ] || { printf '%s' "$cd"; return 0; }
  fi
  # `other` is not the plane's concern.
  case "$role" in solo) _guard_solo "$cmd"; return 0;; esac
  case "$role" in member) _guard_member "$cmd"; return 0;; esac
  case "$role" in other) printf allow; return 0;; esac

  # A forge changed by hand (curl at its API, tea), anywhere in the line.
  if _guard_forge_raw_write "$cmd"; then
    printf 'deny orchestrators do not change forge state directly - the product'"'"'s solo agent opens PRs and lands them (cel pr land)'
    return 0
  fi
  # Opening a PR is not an orchestrator's: the solo agent opens PRs, an
  # orchestrator reads them.
  if _guard_starts "$cmd" 'cel pr open'; then
    printf 'deny the product'"'"'s solo agent opens pull requests; an orchestrator reads them (cel pr view|checks|reviews|list)'
    return 0
  fi
  # Closing and readying a PR is the product's own agent's: its orchestrator
  # may (on its own account's PRs - cel pr, ci checks), the workspace root may not.
  if [ "$role" = root ] && _guard_starts "$cmd" 'cel pr (close|ready)' 'cel ci rerun'; then
    printf 'deny the workspace root closes, readies and reruns nothing on a forge; the product'"'"'s own agent does'
    return 0
  fi
  # The orchestrator's own checkout state: see _guard_orch_owns_checkout above
  # (one command, never a chain). Root is untouched - its rules below already
  # allow git in its config repo and deny anything reaching into repos/ or a
  # herdr worktree.
  if [ "$role" = orchestrator ] && _guard_orch_owns_checkout "$cmd"; then
    printf allow; return 0
  fi
  # THE REST IS JUDGED ONE COMMAND AT A TIME, and the line's verdict is the
  # strictest of its commands': a sanctioned command allows itself, never the
  # commands chained or written after it (`cel fleet; gh pr merge 3`). Every
  # command is normalised in one pass, beside it line for line.
  # Root's git writes are its own config repo's unless the line reaches INTO
  # a product checkout (repos/, also by an earlier cd) or a herdr worktree.
  local i product=1
  if [ "$role" = root ]; then
    product=0
    case "$cmd" in *repos/*|*.herdr/worktrees*|*\ -C\ *) product=1;; esac
  fi
  local -a segs heads
  mapfile -t segs <<<"$cmd"
  mapfile -t heads < <(printf '%s\n' "${segs[@]}" | _guard_normalise)
  for i in "${!segs[@]}"; do
    [[ "${segs[i]}" == *[![:space:]]* ]] || continue
    _guard_orch_command "${segs[i]}" "${heads[i]-}" "$product" || { printf '%s' "$_GO_DENY"; return 0; }
  done
  printf allow
}

# ONE COMMAND of an orchestrator-class line (orchestrator, root, core), with
# its normalised verb: 0 allows it, 1 refuses it with the reason in _GO_DENY.
_guard_orch_command() { # <command> <its verb> <1: a git write is a product write>
  local cmd="$1" head="$2" product="$3"
  # The sanctioned commands. These are the mechanism; refusing them would
  # refuse the orchestrator's actual job - and one allows only itself.
  case "$head" in
    cel|cel\ *|cel-linear|cel-linear\ *) return 0;;
    gh\ pr\ comment|gh\ pr\ comment\ *|gh\ pr\ review|gh\ pr\ review\ *|gh\ issue\ comment|gh\ issue\ comment\ *|gh\ pr\ checks|gh\ pr\ checks\ *)
      return 0;;
  esac
  # Every refusal below names git, herdr, gh or repos/.
  case "$cmd" in *git*|*herdr*|*gh\ *|*repos/*) ;; *) return 0;; esac

  # Repository mutation. An ORCHESTRATOR's cwd is a product checkout, so any
  # git write from it is a product write - denied, in its own checkout or a
  # herdr worktree alike. ROOT's cwd is the workspace directory, which is
  # itself a small git repo of config (workspace.yaml, layouts, notes) that
  # root and the owner legitimately commit to (<product> says which).
  if _guard_git_writes "$cmd"; then
    if [ "$product" -eq 1 ]; then
      _GO_DENY='deny orchestrators do not write to repositories - the product'"'"'s solo agent builds it, opens the PR and lands it (cel pr land)'
      return 1
    fi
  fi

  # Worktrees belong to the solo agent that builds in them. A direct
  # `herdr worktree remove --force` from a coordinator can destroy unlanded work.
  case "$cmd" in
    *herdr\ worktree\ remove*|*herdr\ worktree\ create*)
      _GO_DENY='deny herdr worktree is not called from an orchestrator pane; the product'"'"'s solo agent manages its own worktrees'
      return 1;;
  esac

  # Anything that changes GitHub state. Merging in particular has exactly one
  # path, and it is the one that checks whose PR it is.
  case "$cmd" in
    *gh\ pr\ merge*|*gh\ pr\ close*|*gh\ pr\ ready*|*gh\ pr\ edit*|*gh\ pr\ create*|*gh\ pr\ reopen*)
      _GO_DENY='deny the product'"'"'s solo agent opens and updates PRs and lands them (cel pr land), which checks review and CI'
      return 1;;
    *gh\ release\ *|*gh\ repo\ *|*gh\ api\ *-X\ *|*gh\ api\ *--method*|*gh\ api\ *\ -[fF]\ *|*gh\ api\ *--field*|*gh\ api\ *--raw-field*)
      _GO_DENY='deny orchestrators do not change GitHub state directly'
      return 1;;
  esac

  # Editing files under repos/ by shell. (The native edit tools are checked
  # separately by the hook, by path.)
  if _guard_shell_edits_repos "$cmd"; then
    _GO_DENY='deny orchestrators do not edit files under repos/ - the product'"'"'s solo agent does'
    return 1
  fi
  return 0
}

# A TOOL'S PATH IS JUDGED AS EVERY SPELLING THE TOOL MAY TAKE IT FOR. pi
# reads `@path` as `path` and a file URL as the path it names, decoded
# (resolveToCwd in its tools/path-utils.js); claude and the rest read the same
# text as a plain name. So the text as given, without its `@`, and a file
# URL's path are each judged, and the call is refused when any one is.
_guard_tool_path() { # <path as a tool call gives it> -> _GTP: each path it may name
  local p u
  _GTP=("$1")
  [[ "$1" != @?* ]] || _GTP+=("${1#@}")
  for p in "${_GTP[@]}"; do
    case "$p" in file://*) ;; *) continue ;; esac
    u="${p#file://}"; u="${u#localhost}"
    printf -v u '%b' "${u//%/\\x}"
    _GTP+=("$u")
  done
}

# For the native edit tools (Edit/Write/MultiEdit/NotebookEdit), which never
# pass through a shell: a path under any workspace's repos/ is a repository
# write. Everything else - specs and notes under <ws>/.cel/, the workspace
# file, scratch - is the orchestrator's to write. The forge token is nobody's.
guard_classify_path() { # <role> <file_path>
  local p v
  _guard_tool_path "$2"
  for p in "${_GTP[@]:1}"; do
    v="$(_guard_classify_write "$1" "$p")"
    [ "$v" = allow ] || { printf '%s' "$v"; return 0; }
  done
  _guard_classify_write "$1" "$2"
}
_guard_classify_write() { # <role> <file_path>, one spelling
  local role="$1" path="$2"
  if _guard_names_forge_token "$path"; then printf '%s' "$_GUARD_TOKEN_DENY"; return 0; fi
  if _guard_names_hermes_token "$path"; then printf '%s' "$_GUARD_HERMES_TOKEN_DENY"; return 0; fi
  if _guard_path_reaches _guard_hermes_token_file "$path"; then printf '%s' "$_GUARD_HERMES_TOKEN_DENY"; return 0; fi
  if _guard_names_hermes_home "$path"; then printf '%s' "$_GUARD_HERMES_HOME_DENY"; return 0; fi
  if _guard_path_reaches_launch "$path"; then printf '%s' "$_GUARD_LAUNCH_TOKEN_DENY"; return 0; fi
  if _guard_path_reaches _guard_sandbox_path "$path"; then printf '%s' "$_GUARD_SANDBOX_DENY"; return 0; fi
  if _guard_path_reaches _guard_qa_state_path "$path"; then printf '%s' "$_GUARD_QA_STATE_DENY"; return 0; fi
  if _guard_path_reaches _guard_bridge_path "$path"; then printf '%s' "$_GUARD_BRIDGE_DENY"; return 0; fi
  if _guard_path_reaches _guard_a2a_path "$path"; then printf '%s' "$_GUARD_A2A_DENY"; return 0; fi
  if _guard_path_reaches _guard_step_keys_path "$path"; then printf '%s' "$_GUARD_STEP_KEYS_DENY"; return 0; fi
  if _guard_path_reaches _guard_backlog_path "$path"; then printf '%s' "$_GUARD_BACKLOG_DENY"; return 0; fi
  if _guard_path_reaches _guard_ws_local_path "$path"; then printf '%s' "$_GUARD_WS_LOCAL_DENY"; return 0; fi
  if _guard_path_reaches _guard_checkpoint_path "$path"; then printf '%s' "$_GUARD_CHECKPOINT_DENY"; return 0; fi
  if _guard_path_reaches _guard_pipelines_path "$path"; then printf '%s' "$_GUARD_PIPELINES_DENY"; return 0; fi
  if _guard_path_reaches _guard_retire_path "$path"; then printf '%s' "$_GUARD_RETIRE_DENY"; return 0; fi
  if _guard_path_reaches _guard_runs_path "$path"; then printf '%s' "$_GUARD_RUNS_DENY"; return 0; fi
  if _guard_path_reaches _guard_shared_path "$path"; then printf '%s' "$_GUARD_SHARED_DENY"; return 0; fi
  if _guard_shared_job_own && _guard_path_reaches _guard_shared_job_path "$path"; then printf '%s' "$_GUARD_SHARED_JOB_DENY"; return 0; fi
  if [ "$role" = member ]; then _guard_member_path "$path"; return 0; fi
  if [ "$role" = lead ] || [ "${CEL_ROLE:-}" = lead ]; then _guard_lead_path "$path"; return 0; fi
  # Core writes its own notes and nothing else: it has no workspace, so every
  # path outside its directory belongs to someone whose job it is not.
  if [ "$role" = core ]; then
    local core="${CEL_CORE_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/core}"
    case "$path" in
      "$core"/*) printf allow; return 0;;
      *) printf 'deny core writes only its own notes (%s) - a product agent changes everything else; send it the request' "$core"; return 0;;
    esac
  fi
  case "$role" in solo|other) printf allow; return 0;; esac
  case "$path" in
    */repos/*) printf 'deny orchestrators do not edit files under repos/ - the product'"'"'s solo agent does'; return 0;;
  esac
  printf allow
}

# For the native read tools (Read, read): every role reads freely - except the
# forge token, the team launch tokens, the sandbox key files, the decide
# bridge's folder, core's A2A state, the pipeline's step keys and another
# process's environ or cmdline.
guard_classify_read() { # <role> <file_path>
  local p
  _guard_tool_path "$2"
  for p in "${_GTP[@]}"; do
    if _guard_read_refusal "$p"; then printf '%s' "$_GRR"; return 0; fi
  done
  printf allow
}
_guard_read_refusal() { # <file_path>, one spelling -> 0 and _GRR, the refusal, when it may not be read
  _GRR=""
  if _guard_names_forge_token "$1"; then _GRR="$_GUARD_TOKEN_DENY"
  elif _guard_names_hermes_token "$1"; then _GRR="$_GUARD_HERMES_TOKEN_DENY"
  elif _guard_path_reaches _guard_hermes_token_file "$1"; then _GRR="$_GUARD_HERMES_TOKEN_DENY"
  elif _guard_names_hermes_home "$1"; then _GRR="$_GUARD_HERMES_HOME_DENY"
  elif _guard_path_reaches_launch "$1"; then _GRR="$_GUARD_LAUNCH_TOKEN_DENY"
  elif _guard_path_reaches _guard_sandbox_key_path "$1"; then _GRR="$_GUARD_SANDBOX_DENY"
  elif _guard_path_reaches _guard_bridge_path "$1"; then _GRR="$_GUARD_BRIDGE_DENY"
  elif _guard_path_reaches _guard_a2a_path "$1"; then _GRR="$_GUARD_A2A_DENY"
  elif _guard_path_reaches _guard_step_keys_path "$1"; then _GRR="$_GUARD_STEP_KEYS_DENY"
  elif _guard_shared_job_own && _guard_path_reaches _guard_shared_job_path "$1"; then _GRR="$_GUARD_SHARED_JOB_DENY"
  elif _guard_proc_env_path "$1"; then _GRR="$_GUARD_PROC_ENV_DENY"
  fi
  [ -n "$_GRR" ]
}

# A RUNTIME'S OWN SEARCH AND LIST TOOLS ARE JUDGED BY THE READ TOOL'S RULES.
# Claude's Grep and Glob; omp's grep, glob, find, ast_grep and ast_edit; pi's
# grep, find and ls; OpenCode's grep and glob; agy's grep_search,
# find_by_name and list_dir: each walks a folder and reads, or lists, what is
# under it. Every guard adapter turns such a call into its roots, the
# patterns that narrow them, whether it reads the files it finds or only
# their names, and how deep it walks (docs/runtimes.md has each tool's
# arguments), and asks this one function, which answers with the read tool's
# own reason. A search is wider than a read, so it is refused:
#   - when a root - or, for a root that is a glob (`.../cel/*/token`), the
#     folder it starts from, or the glob spelt out - is one the read tool
#     may not read: a store, or a path in one (_guard_read_refusal);
#   - when a root is a folder ABOVE a store the read tool protects as a
#     folder - the forge token's, the sandbox key files', the decide
#     bridge's, core's A2A state, the step keys - or above a process's
#     environ or cmdline, so the walk would enter it: the cel data folder,
#     ~/.local/share, ~, /, ~/.config/cel, ~/.config, /proc. Such a root
#     stays open only where the call provably keeps out of every store: it
#     lists one folder (ls, list_dir; a find_by_name MaxDepth that stops
#     above the store), or each of its patterns is anchored at the root
#     with a part the store's path does not match (`logs/**`, `inbox/*.jsonl`
#     from the cel data folder). A pattern with no `/` matches a name at any
#     depth, so it keeps nothing out, and neither does `**`, a `!` exclusion
#     or no pattern at all. A pattern ending in a folder above the store
#     keeps nothing out either: that folder may be searched whole;
#   - when a pattern reaches a store from any root: an absolute one, or one
#     whose `..` climbs out of its root, is judged as a root of its own.
# A tool that lists only names reaches a store folder by listing what is in
# it (the read tool refuses that listing too), and never reaches a single
# file such as /proc/<pid>/environ, whose name is no secret. Paths are taken
# as the tools take them: a relative one and a missing one against the
# pane's folder, `~`, `@path` and a file URL (_guard_tool_path), an omp
# line-range or `:raw` selector dropped, `{a,b}` spread out (`{}` and
# `{1..3}` match anything), `.` and `..` folded, symlinks followed - the
# root's own, and the stores', as the read rule follows them. A relative
# root whose first part is a glob (`*/token`) matches at any depth, as omp
# reads it. A pattern is compared without case, so a tool that ignores case
# gets no other answer. Every role is judged, as by the read rule.
# WHAT IT DOES NOT SEE (docs/runtimes.md "What a runtime's own tools can
# still reach"): a symlink BELOW a root - Claude's, pi's and OpenCode's
# walks do not follow one, omp's only under skill://; a team's launch
# folder walked into from the workspace above it (it is judged as a root,
# and its tokens are spent at launch); a name an internal URL stands for
# (omp's local://, skill://, ssh://), judged as the read tool judges it;
# and any tool or runtime with no adapter.
guard_classify_search() { # <role> <contents|names> <depth: all or N> <root count> <root>... [<pattern>...] -> allow | deny <reason>
  local what="$2" depth="$3" n="$4" cwd="${_GUARD_CWD:-$PWD}" r v w h g hr i j k
  if [ "$#" -lt 4 ] || [[ ! "$n" =~ ^[0-9]+$ ]] || [ "$n" -gt $(($# - 4)) ] \
    || { [ "$what" != contents ] && [ "$what" != names ]; }; then
    printf 'deny the guard could not read this search call'"'"'s arguments, so it is refused'; return 0
  fi
  [[ "$depth" =~ ^[1-9][0-9]*$ ]] || depth=all
  shift 4
  local -a roots=("${@:1:n}") pats=("${@:n+1}") texts=() res
  [ "${#roots[@]}" -gt 0 ] || roots=(.)
  # every spelling each root may stand for
  for r in "${roots[@]}"; do
    _guard_tool_path "${r:-.}"
    for v in "${_GTP[@]}"; do
      texts+=("$v")
      while [[ "$v" =~ ^(.+):(raw|conflicts|-?[0-9]+([-+][0-9]+)?(,[0-9]+([-+][0-9]+)?)*)$ ]]; do
        v="${BASH_REMATCH[1]}"; texts+=("$v")
      done
    done
  done
  # each spelling as (the folder the walk starts from, the glob it is narrowed to)
  _GSR_H=(); _GSR_G=()
  for r in "${texts[@]}"; do
    _guard_braces "$r"
    for w in "${_GBR[@]}"; do _guard_search_root "$cwd" "$w" "${pats[@]}"; done
  done
  _guard_search_stores
  _GSJ_S=()
  ! _guard_shared_job_own || _guard_shared_job_stores
  mapfile -t res < <(_guard_resolve "${_GSR_H[@]}" "${_GSS_P[@]}")
  [ "${#res[@]}" -eq $(( ${#_GSR_H[@]} + ${#_GSS_P[@]} )) ] || res=("${_GSR_H[@]}" "${_GSS_P[@]}")
  k="${#_GSR_H[@]}"
  for i in "${!_GSR_H[@]}"; do
    h="${_GSR_H[i]}" g="${_GSR_G[i]}" hr="${res[i]}"
    if _guard_read_refusal "$h" || { [ -n "$g" ] && _guard_read_refusal "${h%/}/$g"; }; then
      printf '%s' "$_GRR"; return 0
    fi
    for j in "${!_GSS_P[@]}"; do
      [ "$what" = contents ] || [ "${_GSS_F[j]}" = 0 ] || continue
      for r in "$h" "$hr"; do
        for v in "${_GSS_P[j]}" "${res[k + j]}"; do
          if _guard_search_reaches "$r" "$g" "$depth" "$v" "${_GSS_F[j]}"; then printf '%s' "${_GSS_R[j]}"; return 0; fi
        done
      done
    done
    # a shared agent's job: no walk into a .cel/shared/ from above but its own folder's
    for r in "$h" "$hr"; do
      [ "${#_GSJ_S[@]}" -gt 0 ] && ! _guard_shared_job_mine "$r" || continue
      for v in "${_GSJ_S[@]}"; do
        if _guard_search_reaches "$r" "$g" "$depth" "$v" 0; then printf '%s' "$_GUARD_SHARED_JOB_DENY"; return 0; fi
      done
    done
  done
  printf allow
}
# The stores a walk may enter, in the read rule's order: _GSS_P[i] its path
# (a part `*` is any name), _GSS_F[i] 1 for a single file, _GSS_R[i] the read
# tool's refusal. A team's launch folder, which any workspace may hold, is
# judged by the read rule alone.
_guard_search_stores() {
  local p
  # one fork for the store folders, not one each: this runs on every search call
  mapfile -t _GSS_P < <(printf '%s/cel/forge\n' "${XDG_CONFIG_HOME:-$HOME/.config}"; _guard_sandbox_dir; printf '/keys\n'
    _guard_bridge_dir; echo; _guard_a2a_dir; echo; _guard_step_keys_dir; echo)
  _GSS_F=(0 0 0 0 0)
  _GSS_R=("$_GUARD_TOKEN_DENY" "$_GUARD_SANDBOX_DENY" "$_GUARD_BRIDGE_DENY" "$_GUARD_A2A_DENY" "$_GUARD_STEP_KEYS_DENY")
  for p in '/proc/*/environ' '/proc/*/cmdline' '/proc/*/task/*/environ' '/proc/*/task/*/cmdline'; do
    _GSS_P+=("$p"); _GSS_F+=(1); _GSS_R+=("$_GUARD_PROC_ENV_DENY")
  done
  # each agent's Hermes peer token, one file in its own config folder
  _GSS_P+=("${XDG_CONFIG_HOME:-$HOME/.config}/*/hermes-a2a.token"); _GSS_F+=(1); _GSS_R+=("$_GUARD_HERMES_TOKEN_DENY")
}
# One root, spelt out, with the tool's patterns -> (folder, glob) pairs added
# to _GSR_H and _GSR_G; an empty glob is the whole walk.
_guard_search_root() { # <folder it is relative to> <root> [<pattern>...]
  local base="$1" w="$2" p q head pos=0
  shift 2
  case "$w" in
    /*|'~'|'~/'*) ;;
    *) [[ "${w%%/*}" != *[*?[]* && "${w%%/*}" != *"$_GUARD_U"* ]] || w="**/$w" ;;
  esac
  _guard_search_fold "$base" "$w"
  _guard_search_split "$_GSF"
  head="$_GSH"
  if [ -n "$_GSQ" ]; then _GSR_H+=("$head"); _GSR_G+=("$_GSQ"); return 0; fi
  for p in "$@"; do
    _guard_braces "$p"
    for q in "${_GBR[@]}"; do
      while [[ "$q" == ./* ]]; do q="${q#./}"; done
      case "$q" in ''|'!'*) continue ;; /*|'~'|'~/'*) _guard_search_root / "$q"; continue ;; esac
      if [[ "/$q/" == */../* ]]; then _guard_search_root "$head" "$q"; continue; fi
      q="${q%/}"
      [[ "$q" == */* ]] || q="**/$q"
      _GSR_H+=("$head"); _GSR_G+=("$q"); pos=1
    done
  done
  [ "$pos" = 1 ] || { _GSR_H+=("$head"); _GSR_G+=(""); }
}
_guard_search_fold() { # <folder> <path, globs kept> -> _GSF: it made absolute, `.` and `..` folded
  local w="$2" part IFS=/
  local -a out=()
  local -; set -f
  case "$w" in '~') w="$HOME" ;; '~/'*) w="$HOME/${w#'~/'}" ;; /*) ;; *) w="$1/$w" ;; esac
  for part in $w; do
    case "$part" in ''|.) ;; ..) [ "${#out[@]}" -eq 0 ] || unset 'out[-1]' ;; *) out+=("$part") ;; esac
  done
  _GSF="/${out[*]}"
}
_guard_search_split() { # <absolute folded path> -> _GSH, its parts before the first with a wildcard; _GSQ, the rest
  local part IFS=/
  local -a head=() rest=()
  local -; set -f
  for part in $1; do
    [ -n "$part" ] || continue
    if [ "${#rest[@]}" -gt 0 ] || [[ "$part" == *[*?[]* || "$part" == *"$_GUARD_U"* ]]; then rest+=("$part"); else head+=("$part"); fi
  done
  _GSH="/${head[*]}"; _GSQ="${rest[*]}"
}
# Does a walk from <folder>, narrowed to <glob>, reach <store>? Paths are
# absolute and folded; a store part `*` is any name.
_guard_search_reaches() { # <folder> <glob or empty> <depth: all or N> <store> <1: the store is one file> -> 0 when it does
  local g="${2//"$_GUARD_U"/*}" depth="$3" file="$5" c s IFS=/
  local -a hc=() sc=() qc=()
  local -i i lh ls kk
  local -; set -f
  for c in $1; do [ -z "$c" ] || hc+=("$c"); done
  for c in $4; do [ -z "$c" ] || sc+=("$c"); done
  lh="${#hc[@]}" ls="${#sc[@]}"
  # the folder and the store part ways: the walk never enters it
  for ((i = 0; i < lh && i < ls; i++)); do
    [ "${sc[i]}" = '*' ] || [ "${sc[i]}" = "${hc[i]}" ] || return 1
  done
  # the folder is the store or in it
  [ "$lh" -lt "$ls" ] || return 0
  # the folder is above it: kk parts down to it, one more to what is in a folder
  kk=$((ls - lh))
  [ "$depth" = all ] || [ "$depth" -ge $((kk + 1 - file)) ] || return 1
  for c in $g; do [ -z "$c" ] || qc+=("$c"); done
  for ((i = 0; i < ${#qc[@]}; i++)); do
    c="${qc[i],,}"
    [[ "$c" != *'**'* ]] || return 0
    # past the store's own path: what is in a store folder, nothing in a file
    [ "$i" -lt "$kk" ] || { [ "$file" = 0 ]; return; }
    s="${sc[lh + i],,}"
    # shellcheck disable=SC2053 # the pattern part is a pattern on purpose
    [ "$s" = '*' ] || [[ "$s" == $c ]] || return 1
  done
  return 0
}

# REA'S TOOLS THAT RUN A PROGRAM ARE A SHELL LINE (owner, 2026-12-06). REA
# (externals.yaml npm_tools) is the reverse-engineering MCP server every
# runtime is registered with. These of its tools (rea-agents 6.10.1) start a
# process on this host or hand a command to a shell or a debugger:
#   capture_process_scenario   executable + arguments, in working_directory,
#                              with environment
#   capture_electron_scenario  executable_path application_path args
#   capture_browser_scenario   browser.executable_path in launch mode (any
#                              absolute executable); connect mode starts
#                              nothing
#   start_frida_session, instrument_with_frida
#                              program + argv (spawn); attaching to a pid
#                              starts nothing
#   observe_native_calls       the open Mach-O, with arguments
#   start_gdb_session          executable
#   start_rizin_debug_session  path, which `rizin -d` splits at whitespace
#                              into the program and its arguments (a
#                              leading dbg:// is the same thing; any other
#                              URI names no program the guard can read)
#   gdb_console, rizin_debug_command, execute_rizin_command, cutter_command
#                              a debugger command, which reaches a shell
#                              (gdb `shell`/`!`/`pipe`, rizin `!`/`!!`/`#!pipe`,
#                              a `|` pipe)
# Each call is read as the shell line it amounts to and judged by
# guard_classify, so what the guard refuses at the shell it refuses here.
# Arguments the guard cannot read fail closed in every pane. In a pane the
# guard confines - every role but `other`, and any cel launch - a debugger
# command is held to an ALLOWLIST (_guard_rea_console_unknown): only commands
# that inspect, break and step, run the session's own program bare (gdb
# `run`/`start`), or reach a shell by its escape (judged as that shell line).
# Anything else - setting the program's arguments in any spelling or prefix
# (gdb `ru x`, `set ar x`, `-gdb-set args`, rizin `e dbg.args=`), running
# code (gdb python/source/define/eval/MI, an inferior function call such as
# `p system("...")` or `$_shell(...)`, rizin `.`, macros, `@@c:`, backticks),
# rizin's `ood`/`doo`/`dor` - is refused, since nothing in the call says what
# runs. observe_native_calls's arguments for the open target are refused
# there too. No one-off covers a REA call: a human-approved command runs in
# the shell tool. Every other REA tool (analysis, passive browser, device,
# install, export) passes untouched, and so does every other MCP server's. A
# tripwire like the rest: a Frida script that builds a command at run time
# still runs it.
GUARD_REA_RUNS='capture_process_scenario capture_electron_scenario capture_browser_scenario start_frida_session instrument_with_frida observe_native_calls start_gdb_session start_rizin_debug_session gdb_console rizin_debug_command execute_rizin_command cutter_command'
_GUARD_REA_NO_ONCE=' No CEL_GUARD_ALLOW_ONCE override covers a REA call: a human-approved one-off runs the command in the shell tool.'

# Each runtime spells a REA tool its own way, from the server name `rea`
# setup registers it under.
guard_rea_tool() { # <tool name, as a runtime spells it> -> REA's own name; 1 when it is not REA's
  case "$1" in
    mcp__rea__?*) printf '%s' "${1#mcp__rea__}" ;;   # claude, pi
    mcp__rea_?*) printf '%s' "${1#mcp__rea_}" ;;     # omp
    mcp_rea_?*) printf '%s' "${1#mcp_rea_}" ;;       # agy
    rea_?*) printf '%s' "${1#rea_}" ;;               # OpenCode
    *) return 1 ;;
  esac
}

# What a REA call runs, one line: `line<TAB><shell line>` (empty: it starts
# nothing), `console<TAB><debugger command>`, `unnamed<TAB><what>` or
# `unread<TAB><why>`. A word is written bare when the shell reads it as
# written, else single-quoted, so the line reads as an agent would type it.
_guard_rea_line() { # <REA tool> <arguments JSON>
  jq -r --arg t "$1" '
    def w: if test("^[A-Za-z0-9_@%+=:,./~^-]+$") then . else @sh end;
    def bad($m): error($m);
    def s($k): .[$k] | if type == "string" and length > 0 then . else bad("\($k) is not a non-empty string") end;
    def os($k): if .[$k] == null then null else s($k) end;
    def l($k): if .[$k] == null then [] elif (.[$k] | type) == "array" and all(.[$k][]; type == "string") then .[$k]
      else bad("\($k) is not a list of strings") end;
    def env: if .environment == null then []
      elif (.environment | type) == "object" and all(.environment[]; type == "string")
      then .environment | to_entries | map(if .key | test("^[A-Za-z_][A-Za-z0-9_]*$") then .key + "=" + (.value | w) else "\(.key)=\(.value)" | @sh end)
      else bad("environment is not an object of strings") end;
    def words($a): ($a[0] | if test("=") then @sh else w end) + ($a[1:] | map(" " + w) | join(""));
    try (
      if type != "object" then bad("its arguments are not an object") else . end
      | if $t == "capture_process_scenario" then
          env as $e | os("working_directory") as $d
          | "line\t" + (if $d then "cd \($d | w) && " else "" end) + (if ($e | length) > 0 then "env \($e | join(" ")) " else "" end)
            + words([s("executable")] + l("arguments"))
        elif $t == "capture_electron_scenario" then "line\t" + words([s("executable_path"), s("application_path")] + l("args"))
        elif $t == "capture_browser_scenario" then
          .browser | if type != "object" then bad("browser is not an object")
            elif .mode == "launch" then "line\t" + (s("executable_path") | w)
            elif .mode == "connect" then "line\t"
            else bad("browser.mode is neither launch nor connect") end
        elif $t == "start_frida_session" or $t == "instrument_with_frida" then
          if .program != null then "line\t" + words([s("program")] + l("argv"))
          elif .mode == "attach" then "line\t"
          else bad("it spawns without naming a program") end
        elif $t == "observe_native_calls" then
          env as $e | os("working_directory") as $d
          | if (l("arguments") | length) > 0 then "unnamed\tthe open target, with arguments" else "line\t" end
        elif $t == "start_gdb_session" then "line\t" + (os("executable") // "" | if . == "" then . else w end)
        elif $t == "start_rizin_debug_session" then
          (s("path") | sub("^dbg://"; "")) as $q
          | if ($q | test("^[A-Za-z][A-Za-z0-9+.-]*://")) then "unnamed\tthe program behind a \($q | split("://")[0]):// URI"
            elif ($q | test("[\"\u0027\\\\`$]")) then bad("its path holds a quote, backslash or expansion rizin reads its own way")
            else [$q | splits("\\s+") | select(. != "")] as $a
              | if ($a | length) == 0 then bad("path is blank") else "line\t" + words($a) end end
        else "console\t" + s("command") end
    ) catch ("unread\t" + (if type == "string" then . else "its arguments" end))' <<<"$2" 2>/dev/null \
    || printf 'unread\tits arguments are not JSON'
}

# A debugger command as the shell line it reaches: a shell escape at the start
# of a command (gdb `shell`, `!`; rizin `!`, `!!`, `#!pipe`) is dropped, the
# rest is read as bash reads it, `|` and `;` included. A rizin open command
# with a dbg:// URI (`o dbg://prog args`, `oo+ dbg://...`) starts that
# program with those arguments: it reads as that command line.
_guard_rea_console() { # <REA tool> <debugger command> -> the shell line
  local dbg='s/(^|;)([[:space:]]*)o[^;!|]*dbg:\/\//\1\2/g'
  [ "$1" != gdb_console ] || dbg=''
  sed -E -e "${dbg:-s/^\$//}" -e 's/(^|;)[[:space:]]*(shell([[:space:]]+|$)|#!pipe([[:space:]]+|$)|!+)/\1 /g' <<<"$2"
}
# THE DEBUGGER ALLOWLIST, for a confined pane: the first piece of a debugger
# command (split at newlines and `;`) that the guard does not know cannot run
# a program, set its arguments or run code. Exact words only - gdb takes any
# unique prefix of a command, so a prefix is never matched as its command.
_GUARD_REA_GDB_OK=' info i inf print p inspect output x ptype whatis list l disassemble backtrace bt where frame f up down break b tbreak delete d disable enable watch rwatch awatch continue c next n step s stepi si nexti ni finish fin until u advance kill k detach display undisplay help h apropos show echo thread run r start starti '
_guard_rea_gdb_ok() { # <one gdb command> -> 0 when it is on the allowlist
  local p="$1" w e
  w="${p%%[[:space:]/]*}"
  case "$_GUARD_REA_GDB_OK" in *" $w "*) ;; *) return 1 ;; esac
  # the session's program runs only bare: arguments are a command line the call does not name
  case "$w" in run|r|start|starti) [ "$p" = "$w" ] || return 1 ;; esac
  [[ "$p" =~ ^(thread|frame|f)[[:space:]]+apply([[:space:]]|$) ]] && return 1
  # no inferior function call ($_shell, system(), ...) and no assignment
  e="$(sed -E 's/(sizeof|alignof|_Alignof)[[:space:]]*\(//g' <<<"$p")"
  [[ "$e" =~ [A-Za-z0-9_\$][[:space:]]*\( ]] && return 1
  [[ "$e" =~ (^|[^=!\<\>])=([^=]|$) ]] && return 1
  return 0
}
_guard_rea_rizin_ok() { # <one rizin command> -> 0 when it is on the allowlist
  local p="$1" head
  [[ "$p" == *'`'* || "$p" == *'@@c:'* || "$p" == *'@e:'* || "$p" == *'$('* ]] && return 1
  p="$(sed -E 's/^[0-9]+//' <<<"$p")"
  head="${p%%[|>]*}"; head="${head%"${head##*[![:space:]]}"}"
  if [[ "$head" =~ ^e([[:space:]]|$) ]]; then
    [[ "$head" =~ ^e([[:space:]]+[A-Za-z0-9_.]+)?$ || "$head" =~ ^e[[:space:]]+asm\.[A-Za-z0-9_.]+[[:space:]]*=[[:space:]]*[^[:space:]@~]*$ ]]
    return
  fi
  [[ "$head" =~ ^(p[A-Za-z0-9]*|a[A-Za-z0-9]*|i[A-Za-z0-9]*|s[a-z+-]*|f[a-z]*|C[A-Za-z]*|/[A-Za-z]*|\?|\?v|\?e|x|dc|dcu|ds|dsi|dso|dsu|dr[a-z]*|db|db-|dbt[a-z]*|dbl|dm[a-z]*|di[a-z]*|dd)([[:space:]@~]|$) ]]
}
_guard_rea_console_unknown() { # <REA tool> <debugger command> -> prints the first refused piece; 0 when there is one
  local tool="$1" p g
  while IFS= read -r p; do
    p="${p#"${p%%[![:space:]]*}"}"; p="${p%"${p##*[![:space:]]}"}"
    [ -n "$p" ] || continue
    if [ "$tool" = gdb_console ]; then
      # a shell escape is judged as the shell line it is
      [[ "$p" =~ ^(shell([[:space:]]|$)|!) ]] && continue
      if [[ "$p" =~ ^(pipe([[:space:]]|$)|\|) ]]; then
        g="${p#pipe}"; g="${g#|}"; g="${g%%|*}"; g="${g#"${g%%[![:space:]]*}"}"; g="${g%"${g##*[![:space:]]}"}"
        [[ "$g" != -* ]] && _guard_rea_gdb_ok "$g" && continue
      elif _guard_rea_gdb_ok "$p"; then continue
      fi
    else
      [[ "$p" =~ ^(!|#!pipe([[:space:]]|$)) ]] && continue
      _guard_rea_rizin_ok "$p" && continue
    fi
    printf '%s' "$p"; return 0
  done < <(tr ';' '\n' <<<"$2")
  return 1
}

# An MCP tool call: allow | deny <reason>. agy's call_mcp_tool names its
# server and tool, and is read as the tool it names.
guard_classify_mcp() { # <role> <tool name> <arguments JSON>
  local role="$1" tool="$2" args="$3" rea out kind text verdict
  if [ "$tool" = call_mcp_tool ]; then
    command -v jq >/dev/null 2>&1 \
      || { printf 'deny jq is not on PATH, so the guard cannot read which MCP tool this call_mcp_tool calls - nothing ran.%s' "$_GUARD_REA_NO_ONCE"; return 0; }
    out="$(jq -r 'if type == "object" and (.ServerName | type) == "string" then
        if .ServerName != "rea" then "other"
        elif (.ToolName | type) == "string" and (.ToolName | test("^[A-Za-z0-9_]+$"))
        then "rea\t" + .ToolName + "\t" + ((.Arguments // {}) | if type == "string" then . else tojson end)
        else "unread" end
      else "unread" end' <<<"$args" 2>/dev/null)" || out=unread
    case "$out" in
      other) printf allow; return 0 ;;
      rea$'\t'*) out="${out#rea$'\t'}"; tool="mcp__rea__${out%%$'\t'*}"; args="${out#*$'\t'}" ;;
      *) printf 'deny the guard cannot read which server and tool this call_mcp_tool calls - nothing ran.%s' "$_GUARD_REA_NO_ONCE"; return 0 ;;
    esac
  fi
  rea="$(guard_rea_tool "$tool")" || { printf allow; return 0; }
  case " $GUARD_REA_RUNS " in *" $rea "*) ;; *) printf allow; return 0 ;; esac
  command -v jq >/dev/null 2>&1 \
    || { printf "deny jq is not on PATH, so the guard cannot read what REA's %s would run - nothing ran.%s" "$rea" "$_GUARD_REA_NO_ONCE"; return 0; }
  out="$(_guard_rea_line "$rea" "$args")"
  kind="${out%%$'\t'*}" text="${out#*$'\t'}"
  # a pane the guard confines: every role but `other`, and any cel launch
  local confined=1 piece
  [ "$role" != other ] || [ -n "${CEL_ROLE:-}" ] || confined=0
  if [ "$kind" = console ]; then
    if [ "$confined" = 1 ] && piece="$(_guard_rea_console_unknown "$rea" "$text")"; then
      printf "deny REA's %s command \`%s\` is not one the guard knows cannot run a program, set its arguments or run code, so it is refused in this pane - nothing ran. A debugger here inspects, breaks and steps, runs the session's own program bare (gdb run/start) and reaches a shell by its escape (judged as that shell line); to run a program with arguments, name both in capture_process_scenario, which the guard reads.%s" "$rea" "${piece:0:200}" "$_GUARD_REA_NO_ONCE"
      return 0
    fi
    kind=line text="$(_guard_rea_console "$rea" "$text")"
  fi
  case "$kind" in
    line)
      [ -n "${text//[[:space:]]/}" ] || { printf allow; return 0; }
      verdict="$(guard_classify "$role" "$text")"
      case "$verdict" in
        deny*) printf "%s - REA's %s runs this as the shell line \`%s\`, judged as one.%s" "$verdict" "$rea" "${text:0:200}" "$_GUARD_REA_NO_ONCE" ;;
        *) printf allow ;;
      esac ;;
    unnamed)
      [ "$confined" = 1 ] || { printf allow; return 0; }
      printf "deny REA's %s would hand arguments to %s, and the call names no program, so the guard cannot read the command line it runs - nothing ran. Name the program and its arguments in capture_process_scenario, which the guard reads.%s" "$rea" "$text" "$_GUARD_REA_NO_ONCE" ;;
    *) printf "deny the guard cannot read what REA's %s would run (%s) - nothing ran.%s" "$rea" "$text" "$_GUARD_REA_NO_ONCE" ;;
  esac
}

# ── a product's lead (CEL_ROLE=lead; lib/run.sh `cel agent start lead`) ───────
# THE LEAD OWNS THE BACKLOG AND WRITES NOTHING ELSE (core/roles/lead.md). It
# runs `cel backlog` (each verb checks the seat itself, and the builder's are
# refused above, _guard_backlog_verb), mails, asks the owner, and reads: repos,
# PRs, CI. It starts and stops no agent or pane, runs no team verb, lands and
# reviews nothing, writes to no forge and to no repository - the workspace's
# own included - and changes no setting. Its files are its own directory,
# <ws>/.cel/products/<p>/lead/ from its launch (CEL_WORKSPACE, CEL_PRODUCT),
# and /tmp; without that scope it is refused everything. No
# CEL_GUARD_ALLOW_ONCE covers it (guard_override_honoured).
_GUARD_LEAD_NO_SCOPE='deny a product lead without its launch scope (CEL_WORKSPACE, CEL_PRODUCT) has no place to stand - relaunch it: cel agent start lead --product <p> --restart'
_guard_lead_scope() { # -> 0 and _GL_DIR, _GL_WS set, or 1
  [[ "${CEL_WORKSPACE:-}" == /* ]] && [[ "${CEL_PRODUCT:-}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || return 1
  local -a r
  mapfile -t r < <(_guard_resolve "$CEL_WORKSPACE/.cel/products/$CEL_PRODUCT/lead" "$CEL_WORKSPACE")
  _GL_DIR="${r[0]:-}" _GL_WS="${r[1]:-}"
  [ -n "$_GL_DIR" ] && [ -n "$_GL_WS" ]
}
_guard_lead_may_write() { # <absolute resolved path> <tool|bash>
  case "$1" in
    "$_GL_DIR"|"$_GL_DIR/"*) return 0 ;;
    "$_GL_WS"|"$_GL_WS/"*) return 1 ;;   # never the workspace, which may itself sit under /tmp
    /tmp/*|"${TMPDIR:-/tmp}"/*) return 0 ;;
  esac
  [ "$2" = bash ] || return 1
  case "$1" in /dev/null|/dev/stdout|/dev/stderr|/dev/tty|/dev/fd/*) return 0 ;; esac
  return 1
}
_guard_lead_where() { # -> where a lead may write, for a refusal
  printf 'the product lead writes only its own notes, under %s/ (and /tmp) - the backlog changes through cel backlog, everything else through the builder (cel inbox send %s-orch)' \
    "$_GL_DIR" "$CEL_PRODUCT"
}
# THE CEL VERBS A LEAD RUNS: its backlog, mail, the owner questions and
# to-dos it files (never answers), and reads. Everything else - a setting
# (mode, learn add, release, update), a preview, another agent's verbs - is refused.
_guard_lead_cel_ok() { # <normalised segment> -> 0 when allowed
  [ "$1" = cel ] \
  || [[ "$1" =~ ^cel\ (backlog|inbox|fleet|version|help|people)(\ |$) \
  || "$1" =~ ^cel\ decide\ (ask|todo|list|withdraw|confirm|help)(\ |$) \
  || "$1" =~ ^cel\ box\ budget(\ |$) \
  || "$1" =~ ^cel\ agent\ list(\ |$) \
  || "$1" =~ ^cel\ team\ (status|help)(\ |$) \
  || "$1" =~ ^cel\ talk\ (reply|help)(\ |$) \
  || "$1" =~ ^cel\ repo\ (info|whoami)(\ |$) \
  || "$1" =~ ^cel\ pr\ (view|checks|reviews|list|approvals)(\ |$) \
  || "$1" =~ ^cel\ ci\ (list|view|logs|runners)(\ |$) \
  || "$1" =~ ^cel\ learn\ list(\ |$) ]]
}
_guard_lead() { # <command> -> allow | deny <reason>
  local cmd="$1" i seg d t k r p
  # _guard_member_git judges git for a reader: never a builder's writes.
  local _GM_ROLE=lead
  _guard_lead_scope || { printf '%s' "$_GUARD_LEAD_NO_SCOPE"; return 0; }
  p="$CEL_PRODUCT"
  if _guard_starts "$cmd" 'cel agent (start|restart|stop)' 'cel (core|console)' 'cel ws (up|down|reset)' \
       'herdr agent (start|stop)' 'herdr worktree' 'herdr pane (close|split|send-text|send-keys|run)' 'herdr (tab|workspace) (create|close)'; then
    printf 'deny the product lead starts and stops no agents or panes - ask core, or %s-orch' "$p"; return 0
  fi
  if _guard_rex_writes "$cmd"; then
    printf 'deny the product lead runs only read-only rex commands (ls, inspect, capture) - ask core, or %s-orch' "$p"; return 0
  fi
  if _guard_starts "$cmd" 'cel team (start|add|retire|close|cap|event|verdict|ack)'; then
    printf 'deny a feature team is the builder'"'"'s (%s-orch); the lead reads it with cel team status' "$p"; return 0
  fi
  if _guard_starts "$cmd" 'cel (pr|here) (land|review)' 'cel afk' 'gh pr merge' 'gh api .*pulls/[0-9]+/merge' \
       'tea (pr|pulls|pull) (merge|m)' 'curl .*/pulls/[0-9]+/merge[^ ]*'; then
    printf 'deny the product lead judges acceptance (cel backlog accept|reject); %s-orch lands, and its reviewer reviews the code' "$p"; return 0
  fi
  if _guard_forge_raw_write "$cmd" || _guard_gh_api_writes "$cmd" \
     || _guard_starts "$cmd" 'cel pr (open|close|ready)' 'cel ci rerun' 'gh pr (create|merge|close|ready|reopen|edit|review|comment|checkout)' \
          'gh issue (create|close|reopen|edit|comment|delete|transfer|lock|unlock|pin|unpin)' \
          'gh release (create|delete|edit|upload)' 'gh repo (create|delete|edit|fork|rename|archive|unarchive|sync|clone)' \
          'gh run (rerun|cancel|delete)' 'gh workflow (run|enable|disable)'; then
    printf 'deny the product lead writes to no forge - no PR, comment, review or API write; tell the builder: cel inbox send %s-orch "..."' "$p"; return 0
  fi
  # git reads its environment before its options (as for a member).
  if [[ "$cmd" =~ (^|[^A-Za-z0-9_])GIT_[A-Z0-9_]+= ]]; then
    printf 'deny the product lead sets no GIT_* environment: it could point git at another repository or config'; return 0
  fi
  _guard_walk "$cmd"
  for i in "${!_GW_SEG[@]}"; do
    seg="${_GW_SEG[i]}"
    case "$seg" in
      git|"git "*)
        d="$(_guard_member_git "$seg" "${_GW_DIRS[i]}")"
        [ -z "$d" ] || { printf 'deny the product lead writes no repository, the workspace'"'"'s own included (%s) - the backlog changes through cel backlog, code through %s-orch' "$seg" "$p"; return 0; } ;;
      cel|"cel "*)
        _guard_lead_cel_ok "$seg" \
          || { printf 'deny the product lead runs only cel backlog, inbox, talk reply, decide ask|todo|list|withdraw|confirm, fleet, box budget, agent list, team status, people, learn list and forge reads (repo info|whoami, pr view|checks|reviews|list|approvals, ci list|view|logs|runners) - not: %s' "$seg"; return 0; } ;;
    esac
  done
  # Every shell write target, from every directory the command may run in.
  local -a ds abs=() src=() res
  for i in "${!_GW_SEG[@]}"; do
    IFS=$'\t' read -r -a ds <<< "${_GW_DIRS[i]}"
    while IFS= read -r t; do
      [ -n "$t" ] || continue
      [ "$t" != '?' ] || { printf 'deny %s - and where `%s` writes cannot be told' "$(_guard_lead_where)" "${_GW_SEG[i]}"; return 0; }
      for d in "${ds[@]}"; do
        _guard_norm "$d" "$t" || { printf 'deny %s - and where %s is (in `%s`) cannot be told' "$(_guard_lead_where)" "$t" "${_GW_SEG[i]}"; return 0; }
        abs+=("$_GN"); src+=("$t")
      done
    done < <(_guard_seg_targets "${_GW_SEG[i]}")
  done
  if [ "${#abs[@]}" -gt 0 ]; then
    mapfile -t res < <(_guard_resolve "${abs[@]}")
    for k in "${!abs[@]}"; do
      r="${res[k]:-${abs[k]}}"
      _guard_lead_may_write "$r" bash || { printf 'deny %s - not %s' "$(_guard_lead_where)" "${src[k]}"; return 0; }
    done
  fi
  printf allow
}
# The native edit tools for a lead: its own directory and /tmp. A relative
# path is the pane's (_GUARD_CWD).
_guard_lead_path() { # <file_path> -> allow | deny <reason>
  local p="$1" r
  _guard_lead_scope || { printf '%s' "$_GUARD_LEAD_NO_SCOPE"; return 0; }
  _guard_norm "${_GUARD_CWD:-$PWD}" "$p" || { printf 'deny %s - and where %s is cannot be told' "$(_guard_lead_where)" "$p"; return 0; }
  r="$(_guard_resolve "$_GN")"
  _guard_lead_may_write "${r:-$_GN}" tool || { printf 'deny %s - not %s' "$(_guard_lead_where)" "$p"; return 0; }
  printf allow
}

# CORE'S A2A STATE IS HOST-ONLY (docs/a2a.md): its peers' token hashes, its
# config, the tasks and the audit log live under
# ${XDG_DATA_HOME:-~/.local/share}/cel/a2a/, written by `cel a2a` and its unit
# alone. An agent that wrote there could add itself a peer, move the
# listener, or answer a task as core without going through core; switching
# the service and minting or removing a peer token are the owner's, at his
# own terminal (`cel a2a on|off|peer add|peer remove` refuse anything else
# too: rust/crates/cel-a2a/src/person.rs). A shell command naming the folder
# - spelt out, by a glob, or built from the data folder and pieces - is
# refused whole, and no tool reads or writes under it. Best-effort, like
# every same-user rule here. Agents read it with cel a2a status|list|show,
# and core answers with cel a2a reply|progress.
_guard_a2a_dir() { printf ${1:+-v "$1"} '%s/cel/a2a' "${XDG_DATA_HOME:-$HOME/.local/share}"; }
_guard_a2a_path() { # <absolute path> -> 0 when it is the A2A folder or in it
  local d; _guard_a2a_dir d
  [ "$1" = "$d" ] || [[ "$1" == "$d"/* ]]
}
_guard_names_a2a_state() { # <command-or-path> - the literal spelling
  [[ "$1" =~ (^|/)cel/a2a([^A-Za-z0-9_.-]|$) ]] && return 0
  # built from the data folder and pieces: "$XDG_DATA_HOME/cel/" + "a2a" ...
  [[ "$1" =~ (XDG_DATA_HOME|\.local/share|share/cel) ]] && [[ "$1" == *a2a* ]]
}
_guard_cmd_reaches_a2a() { # <command> -> 0 when it does
  _guard_names_a2a_state "$1" && return 0
  # The path walk is the guard's dearest check, run on every line: a line
  # that names no "a2a" and holds no glob cannot reach the folder by its
  # words (a symlink to it under another name is beyond this rule, as it is
  # beyond a glob-free reading of any other).
  [[ "$1" == *a2a* || "$1" == *[*?[]* ]] || return 1
  _guard_cmd_reaches _guard_a2a_path "$1" && return 0
  _guard_glob_reaches "$(_guard_a2a_dir)" "$1"
}
_guard_a2a_verb() { # <command lines> -> 0 when one switches the service or changes a peer
  _guard_starts "$1" 'cel a2a (on|off|peer add|peer remove)'
}
_GUARD_A2A_DENY='deny core'"'"'s A2A state (~/.local/share/cel/a2a/: peer token hashes, config, tasks, audit) is host-only - read it with cel a2a status|list|show; core answers a task with cel a2a reply|progress'
_GUARD_A2A_VERB_DENY='deny cel a2a on|off and peer add|remove are the owner'"'"'s, at his own terminal - a peer token printed to an agent is a token that agent holds; ask the owner'

# A PIPELINE'S STEP KEYS ARE HOST-ONLY (docs/pipelines.md "Step keys"): each
# round of an agent step has a secret its handover must carry, kept under
# ${XDG_DATA_HOME:-~/.local/share}/cel/step-keys/ by the run engine alone,
# and given to that step's agent only - put into its sandbox, or printed by
# `cel pipeline key`, which refuses any other agent. An agent that read the
# folder could hand over for another agent's step. A shell command naming
# it - spelt out, by a glob, or built from the data folder and pieces - is
# refused whole, and no tool reads or writes under it. Best-effort, like
# every same-user rule here.
_guard_step_keys_dir() { printf ${1:+-v "$1"} '%s/cel/step-keys' "${XDG_DATA_HOME:-$HOME/.local/share}"; }
_guard_step_keys_path() { # <absolute path> -> 0 when it is the step-keys folder or in it
  local d; _guard_step_keys_dir d
  [ "$1" = "$d" ] || [[ "$1" == "$d"/* ]]
}
_guard_names_step_keys() { # <command-or-path> - the literal spelling
  [[ "$1" =~ (^|/)cel/step-keys([^A-Za-z0-9_.-]|$) ]] && return 0
  # built from the data folder and pieces: "$XDG_DATA_HOME/cel/" + "step-keys" ...
  [[ "$1" =~ (XDG_DATA_HOME|\.local/share|share/cel) ]] && [[ "$1" == *step*keys* || "$1" == *step-key* ]]
}
_guard_cmd_reaches_step_keys() { # <command> -> 0 when it does
  _guard_names_step_keys "$1" && return 0
  [[ "$1" == *keys* || "$1" == *[*?[]* ]] || return 1
  _guard_cmd_reaches _guard_step_keys_path "$1" && return 0
  _guard_glob_reaches "$(_guard_step_keys_dir)" "$1"
}
_GUARD_STEP_KEYS_DENY='deny a pipeline'"'"'s step keys (~/.local/share/cel/step-keys/) are host-only - an agent gets its own step'"'"'s key with cel pipeline key <product> <run-id> <step>'

# ── omp: a heavy command runs as its own process ────────────────────────────
# OMP'S BASH TOOL IS A SHELL INSIDE THE OMP PROCESS, and that shell runs a
# bare `bash` or `sh` itself: no child starts, the script's memory is the
# agent's own and is never given back. On 2026-12-08 an orchestrator went
# from 0.6 to 3.3 GiB in two minutes on `(time timeout 280 bash check.sh)`
# and was killed for memory three times. Measured on omp 19.4.5: a bare
# `bash`/`sh` stays inside omp wherever the shell resolves the word - first
# on a line, under `time`, its built-in `timeout`, `command` or `env`, in
# `( )`, `$( )`, a pipe, or with `&` - and no setting moves it out. A name
# with a slash always starts a real process, and so does everything a real
# process starts (`/usr/bin/timeout 60 bash x`, `nice bash x`, `cel ...`).
# The launch switches omp's built-in `timeout` off (lib/run.sh
# _run_launch_env), which covers `timeout N bash x` in an agent started
# since; this rule covers the rest, and every agent started before.
#
# So in an omp agent's bash call a bare `timeout`, `time`, `bash` or `sh` at
# a command position is refused, naming the path to type. Read from the
# shell's own top-level commands (_guard_lines' top-level view) after cel
# message arguments are blanked (_guard_data_blank): a word inside quotes, a
# heredoc body or an array literal is never a command position; assignments
# and the keywords in front of a command are stepped over, and so are
# `time`, `timeout`, `command` and `env`, to the shell they run. `time` and
# `timeout` with nothing to run, `command -v`, and a one-word line between
# `case` and `esac` (a pattern) are left alone. A TRIPWIRE like the rest: a
# command held in a variable, an `eval` or `source`, and the built-in
# utilities that run a command line (`xargs`, `find -exec`, `flock`) still
# reach the built-in shell.
read -r -d '' _GUARD_OMP_AWK <<'AWK' || :
function endw() {
  if (!inw) return
  if (drop) drop = 0
  else { nw++; W[nw] = val; Q[nw] = quoted }
  inw = 0; val = ""; quoted = 0
}
# One command's words as bash splits them - W[1..nw], quotes and backslashes
# removed, Q[i] set when any of word i was quoted - without its redirections.
function words(s,   n, i, j, c, nx, pd) {
  nw = 0; inw = 0; val = ""; quoted = 0; drop = 0; pd = 0; n = length(s)
  for (i = 1; i <= n; i++) {
    c = substr(s, i, 1); nx = substr(s, i + 1, 1)
    if (pd == 0 && (c == " " || c == "\t")) { endw(); continue }
    if (pd == 0 && (c == "<" || c == ">" || (c == "&" && nx == ">"))) {
      # a redirection: its descriptor, its operator and its target are no word
      if (inw && !quoted && val ~ /^[0-9]+$/) { inw = 0; val = "" }
      endw()
      while (i < n && substr(s, i + 1, 1) ~ /[<>&|]/) i++
      drop = 1; continue
    }
    inw = 1
    if (c == "\\") { val = val nx; i++; quoted = 1; continue }
    if (c == "\047" || (c == "$" && nx == "\047")) {
      if (c == "$") i++
      j = index(substr(s, i + 1), "\047")
      if (!j) { val = val substr(s, i + 1); i = n } else { val = val substr(s, i + 1, j - 1); i += j }
      quoted = 1; continue
    }
    if (c == "\"") {
      for (i++; i <= n; i++) {
        c = substr(s, i, 1)
        if (c == "\\") { val = val substr(s, i + 1, 1); i++; continue }
        if (c == "\"") break
        val = val c
      }
      quoted = 1; continue
    }
    # an array literal is one word: a=(x y)
    if (c == "(" && (pd > 0 || val ~ /=$/)) pd++
    else if (c == ")" && pd > 0) pd--
    val = val c
  }
  endw()
}
function hit(w) { if (!(w in seen)) { seen[w] = 1; hits = hits (hits == "" ? "" : " ") w } }
function walk(   i, w) {
  i = 1
  while (i <= nw && (W[i] ~ /^[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?\+?=/ || (!Q[i] && W[i] ~ /^(if|then|else|elif|do|while|until|!|\{|\})$/))) i++
  if (i > nw) return
  if (!Q[i] && W[i] == "case") { incase++; return }
  if (!Q[i] && W[i] == "esac") { if (incase > 0) incase--; return }
  # between case and esac a line of one word is a pattern
  if (incase > 0 && nw == 1) return
  while (i <= nw) {
    w = W[i]
    if (w == "bash" || w == "sh") { hit(w); return }
    if (w == "time" || w == "timeout") {
      if (i == nw) return
      hit(w); i++
      while (i <= nw && W[i] ~ /^-/) i += (W[i] ~ /^(-s|-k|--signal|--kill-after)$/) ? 2 : 1
      if (w == "timeout") i++
      continue
    }
    if (w == "command") {
      i++
      while (i <= nw && W[i] ~ /^-/) { if (W[i] ~ /^-[A-Za-z]*[vV]/) return; i++ }
      continue
    }
    if (w == "env") {
      i++
      while (i <= nw && (W[i] ~ /^-/ || W[i] ~ /^[A-Za-z_][A-Za-z0-9_]*=/)) i += (W[i] ~ /^(-u|--unset|-C|--chdir)$/) ? 2 : 1
      continue
    }
    return
  }
}
{ words($0); walk() }
END { printf "%s", hits }
AWK
# The path to type for one of those words: the usual one, else wherever this
# box keeps the program, else nothing (GNU time is not on every box).
_guard_omp_path() { # <timeout|time|bash|sh>
  local p
  case "$1" in bash|sh) p="/bin/$1" ;; *) p="/usr/bin/$1" ;; esac
  [ -x "$p" ] || p="$(type -P "$1" 2>/dev/null)" || p=""
  printf '%s' "$p"
}
guard_omp_own_process() { # <command> -> a deny line when omp would keep part of it inside itself; else nothing
  local hits w p fix=""
  [[ "$1" == *time* || "$1" == *sh* ]] || return 0
  hits="$(_guard_lines "$(_guard_data_blank "$1")" " " 1 | LC_ALL=C awk "$_GUARD_OMP_AWK" 2>/dev/null)" || return 0
  [ -n "$hits" ] || return 0
  for w in $hits; do
    p="$(_guard_omp_path "$w")"
    if [ -n "$p" ]; then fix+="${fix:+, }\`$w\` -> $p"
    else fix+="${fix:+, }\`$w\` -> leave it out (this box has no $w program)"; fi
  done
  printf 'deny on omp a bare `timeout`, `time`, `bash` or `sh` keeps the work inside your own omp process - no child process starts, and the memory it uses is charged to you and never given back (omp agents have been killed for it). Type the path so it starts a real process: %s. Nothing ran - retype the line; no CEL_GUARD_ALLOW_ONCE override covers this' "$fix"
}
# Is the process that asked - this classifier's parent - omp itself? Its
# adapter (tools/hooks/orchestrator-guard.omp.ts) runs the classifier as a
# direct child; pi loads the same adapter, and its bash tool starts a real shell.
_guard_caller_is_omp() {
  local c=""
  { read -r c < "/proc/$PPID/comm"; } 2>/dev/null || return 1
  [ "$c" = omp ]
}
