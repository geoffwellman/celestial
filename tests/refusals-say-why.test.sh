# shellcheck shell=bash
# A COMMAND THAT NEEDS A WORKSPACE SAYS WHY IT STOPS, ON STANDARD ERROR. Run from
# no workspace, in an empty folder, with a made-up home, registry and state and no
# agent identity in the environment, every cel command that needs a workspace (and
# cannot tell which) must end with a status other than 0, print nothing on standard
# output (with --json too) and print one line on standard error that names the
# workspace. The units come from cel's own dispatch table (tests/lib/cel_units.py),
# so a new command is covered: a unit that is in neither table below fails the test.
#
# NEED: the arguments that must refuse, one set per case ("outside" = no workspace
# named; "NOSUCHWS" = a name that is not registered). A ";;" separates the sets.
# SKIP: the reason a command is not run here - it needs no workspace, or running it
# would act on the box (start, stop, delete, send, install), or it is a role or
# herdr refusal this test does not cover. Nothing in SKIP is run.

_rsw_units() { python3 "$CEL_ROOT/tests/lib/cel_units.py" "$CEL_ROOT"; }

_rsw_run() { # <args...>: one cel run in the empty folder, env cleaned, 20s, its own state folder
  local R; R="$(mktemp -d "$T/r.XXXXXX")"; mkdir -p "$R/home" "$R/data" "$R/config" "$R/cache" "$R/state"
  ln -s "$T/xdg/data/cel" "$R/data/cel"
  ( cd "$T/empty" && env -u CEL_WORKSPACE -u CEL_INBOX_WS -u CEL_INBOX_ME -u CEL_PRODUCT -u CEL_SESSION_ID \
      HOME="$R/home" XDG_DATA_HOME="$R/data" XDG_CONFIG_HOME="$R/config" XDG_CACHE_HOME="$R/cache" \
      XDG_STATE_HOME="$R/state" CEL_REGISTRY="$T/registry.yaml" \
      /usr/bin/timeout 20 "$CEL_ROOT/bin/cel" "$@" >"$T/out" 2>"$T/err" </dev/null; echo $? )
}

# Checks one refusal. Prints a reason line when it fails, nothing when it passes.
_rsw_check() { # <label> <status> -> stdout empty, status != 0, one stderr line naming the workspace
  local label="$1" rc="$2" n
  [ "$rc" -ne 0 ] || { echo "$label: status 0"; return; }
  n="$(wc -c <"$T/out" | tr -d ' ')"
  [ "$n" -eq 0 ] || { echo "$label: standard output: $(head -c 100 "$T/out" | tr '\n' ' ')"; return; }
  n="$(grep -c . "$T/err")"
  [ "$n" -eq 1 ] || { echo "$label: $n line(s) on standard error, want 1"; return; }
  grep -qi 'workspace' "$T/err" || { echo "$label: standard error does not name the workspace: $(head -n1 "$T/err" | cut -c1-120)"; return; }
}

# Units that need a workspace: the arguments that must refuse. The JSON units get --json too.
declare -A _RSW_NEED=(
  ["agent start"]="reviewer --repo r --pr 1 ;; reviewer --repo r --pr 1 --workspace NOSUCHWS"
  ["backlog accept"]="b1 --pr nosuch#1 --head 0123456789abcdef0123456789abcdef01234567 ;; b1 --pr nosuch#1 --head 0123456789abcdef0123456789abcdef01234567 --workspace NOSUCHWS"
  ["backlog add"]="--title T ;; --title T --workspace NOSUCHWS"
  ["backlog archive"]="b1 ;; b1 --workspace NOSUCHWS"
  ["backlog assign"]="b1 --to none ;; b1 --to none --workspace NOSUCHWS"
  ["backlog built"]="b1 ;; b1 --workspace NOSUCHWS"
  ["backlog drop"]="b1 --why T ;; b1 --why T --workspace NOSUCHWS"
  ["backlog edit"]="b1 --title T ;; b1 --title T --workspace NOSUCHWS"
  ["backlog link"]="b1 --pr nosuch#1 ;; b1 --pr nosuch#1 --workspace NOSUCHWS"
  ["backlog list"]=" ;; --workspace NOSUCHWS"
  ["backlog next"]=" ;; --workspace NOSUCHWS"
  ["backlog rank"]="b1 1 ;; b1 1 --workspace NOSUCHWS"
  ["backlog ready"]="b1 ;; b1 --workspace NOSUCHWS"
  ["backlog reject"]="b1 --pr nosuch#1 --head 0123456789abcdef0123456789abcdef01234567 --note T ;; b1 --pr nosuch#1 --head 0123456789abcdef0123456789abcdef01234567 --note T --workspace NOSUCHWS"
  ["backlog release"]="b1 ;; b1 --workspace NOSUCHWS"
  ["backlog restore"]="b1 ;; b1 --workspace NOSUCHWS"
  ["backlog search"]="words ;; words --workspace NOSUCHWS"
  ["backlog show"]="b1 ;; b1 --workspace NOSUCHWS"
  ["backlog sync"]=" ;; --workspace NOSUCHWS"
  ["backlog take"]="b1 ;; b1 --workspace NOSUCHWS"
  ["checkpoint gate"]=" ;; --workspace NOSUCHWS"
  ["checkpoint labels"]=" ;; --workspace NOSUCHWS"
  ["checkpoint list"]=" ;; --workspace NOSUCHWS"
  ["checkpoint preview"]="nosuch#1 ;; nosuch#1 --workspace NOSUCHWS"
  ["checkpoint record"]="nosuch#1 ;; nosuch#1 --workspace NOSUCHWS"
  ["checkpoint replay"]="--dry-run ;; --dry-run --workspace NOSUCHWS"
  ["checkpoint show"]="nosuch#1 ;; nosuch#1 --workspace NOSUCHWS"
  ["ci list"]="nosuchrepo ;; nosuchrepo --workspace NOSUCHWS"
  ["ci logs"]="nosuchrepo 1 ;; nosuchrepo 1 --workspace NOSUCHWS"
  ["ci rerun"]="nosuchrepo 1 ;; nosuchrepo 1 --workspace NOSUCHWS"
  ["ci runners"]="nosuchrepo ;; nosuchrepo --workspace NOSUCHWS"
  ["ci view"]="nosuchrepo 1 ;; nosuchrepo 1 --workspace NOSUCHWS"
  # Under a name that is not registered it files the notice, as mail does: that makes the mailbox, so it is not asked here.
  ["decide notice"]="landed --title x"
  ["fleet"]="--workspace NOSUCHWS"
  ["decide return-due"]="--workspace NOSUCHWS"
  ["gateway opencode-models"]="--sync --agent a ;; --sync --workspace NOSUCHWS --agent a"
  ["image build"]="nosuch ;; nosuch --workspace NOSUCHWS"
  ["image rollback"]="nosuch ;; nosuch --workspace NOSUCHWS"
  # with an unknown name its standard output is still a number: asked with its states, below
  ["inbox count"]=" "
  ["inbox cursors"]=" "
  ["inbox export"]=" "
  ["inbox mail"]=" "
  ["inbox notice"]="landed --title x"
  ["inbox path"]=" "
  ["inbox read"]=" ;; --workspace NOSUCHWS"
  ["inbox resolve"]="0badc0de"
  ["learn add"]="x y ;; x y --dir NOSUCHWS"
  ["learn list"]=" ;; --dir NOSUCHWS"
  ["learn reinforce"]="1 ;; 1 --dir NOSUCHWS"
  ["learn render"]=" ;; --dir NOSUCHWS"
  ["learn stow"]=" ;; --dir NOSUCHWS"
  ["mode"]=" ;; --workspace NOSUCHWS"
  ["people"]=" ;; --workspace NOSUCHWS"
  ["pipeline adopt"]="nosuch#1"
  ["pipeline key"]="nosuch run step"
  ["pipeline resume"]="nosuch#1 job"
  ["pipeline review"]="nosuch nosuch#1 --head 0123456789abcdef0123456789abcdef01234567"
  ["pipeline run"]="list"
  ["pipeline save"]="nosuch"
  ["pipeline tick"]=" "
  ["pipeline validate"]="nosuch"
  ["pipeline verdict"]="nosuch nosuch#1 approved --head 0123456789abcdef0123456789abcdef01234567 --by rev"
  ["pipeline verdicts"]="nosuch nosuch#1 --head 0123456789abcdef0123456789abcdef01234567"
  ["pr approvals"]="nosuch#1 ;; nosuch#1 --workspace NOSUCHWS"
  ["pr checks"]="nosuch#1 ;; nosuch#1 --workspace NOSUCHWS"
  ["pr close"]="nosuch#1 ;; nosuch#1 --workspace NOSUCHWS"
  ["pr land"]="nosuch#1 ;; nosuch#1 --workspace NOSUCHWS"
  ["pr list"]="nosuch ;; nosuch --workspace NOSUCHWS"
  ["pr open"]="nosuch ;; nosuch --workspace NOSUCHWS"
  ["pr ready"]="nosuch#1 ;; nosuch#1 --workspace NOSUCHWS"
  ["pr review"]="nosuch#1 approved --head 0123456789abcdef0123456789abcdef01234567 --by rev ;; nosuch#1 approved --head 0123456789abcdef0123456789abcdef01234567 --by rev --workspace NOSUCHWS"
  ["pr reviews"]="nosuch#1 ;; nosuch#1 --workspace NOSUCHWS"
  ["pr view"]="nosuch#1 ;; nosuch#1 --workspace NOSUCHWS"
  ["profiles"]=" ;; --workspace NOSUCHWS"
  ["qa"]="shots nosuch#1 --why x ;; shots nosuch#1 --why x --workspace NOSUCHWS"
  ["release"]="status"
  ["repo info"]="nosuchrepo ;; nosuchrepo --workspace NOSUCHWS"
  ["repo whoami"]=" ;; --workspace NOSUCHWS"
  ["serve preview"]="nosuch#1 ;; nosuch#1 --workspace NOSUCHWS"
  ["services logs"]="nosuch ;; nosuch --workspace NOSUCHWS"
  ["services open"]="nosuch ;; nosuch --workspace NOSUCHWS"
  ["services restart"]="nosuch ;; nosuch --workspace NOSUCHWS"
  ["services start"]="nosuch ;; nosuch --workspace NOSUCHWS"
  ["services stop"]="nosuch ;; nosuch --workspace NOSUCHWS"
  ["spike new"]="x ;; x --workspace NOSUCHWS"
  ["spike promote"]="x"
  ["skills"]="list --ws NOSUCHWS"
  ["talk"]="reply abcdef12 --text x ;; reply abcdef12 --text x --workspace NOSUCHWS"
  ["team add"]="feature-x qa ;; feature-x qa --workspace NOSUCHWS"
  ["team cap"]="feature-x 1 ;; feature-x 1 --workspace NOSUCHWS"
  ["team close"]="feature-x ;; feature-x --workspace NOSUCHWS"
  ["team event"]="feature-x task.ready ;; feature-x task.ready --workspace NOSUCHWS"
  ["team retire"]="feature-x alias ;; feature-x alias --workspace NOSUCHWS"
  ["team start"]="feature-x --product nosuch ;; feature-x --product nosuch --workspace NOSUCHWS"
  ["team status"]=" ;; --workspace NOSUCHWS"
  ["team verdict"]="feature-x --repo r --head 0123456789abcdef0123456789abcdef01234567 pass ;; feature-x --repo r --head 0123456789abcdef0123456789abcdef01234567 pass --workspace NOSUCHWS"
  ["ws down"]=" ;; NOSUCHWS"
  ["ws env"]="NOSUCHWS"
  ["ws push"]=" ;; NOSUCHWS"
  ["ws reset"]=" ;; NOSUCHWS"
  ["ws status"]="NOSUCHWS"
  ["ws sync"]="NOSUCHWS"
  ["ws up"]=" ;; NOSUCHWS"
)

# Units whose --json form must refuse as well: nothing on standard output, not even half an answer.
_RSW_JSON="|backlog list|backlog next|backlog show|backlog search|checkpoint gate|checkpoint labels|checkpoint list|checkpoint show|team status|"

# Units that answer a NAMED unknown workspace with --json as a state, not a half answer: status
# not 0 and .state "no_workspace" on stdout. Without --json they refuse as the NEED table says.
_RSW_STATE="|inbox count|inbox read|"

# Units a refusal check does not run here, with the reason.
declare -A _RSW_SKIP=(
  ["a2a"]="the A2A server for the owner's apps; no workspace"
  ["afk log"]="reads box-wide AFK state; no workspace"
  ["afk off"]="changes AFK state; box-wide"
  ["afk on"]="changes AFK state; box-wide"
  ["afk rebase-retry"]="acts on a rebase; box-wide"
  ["afk resolve-thread"]="acts on a review thread; box-wide"
  ["afk status"]="reads box-wide AFK state; no workspace"
  ["agent help"]="help"
  ["agent list"]="reads the live agent inventory (herdr), which the suite fence refuses"
  ["agent note"]="writes a note on a session by pid; no workspace"
  ["agent restart"]="reads the live agent inventory (herdr), which the suite fence refuses"
  ["agent stop"]="reads the live agent inventory (herdr), which the suite fence refuses"
  ["review sync"]="role refusal: only a PR's reviewer runs it, in its checkout"
  ["team ack"]="identity refusal: refuses on who runs it before the workspace; out of scope"
  ["backlog help"]="help"
  ["agent owed"]="reads the box-wide resume list; no workspace"
  ["agent regroup"]="moves agent panes on the box; acts"
  ["agent rex-upgrade"]="upgrades the Rex server; acts"
  ["agent runtimes"]="reads the box-wide runtime table; no workspace"
  ["agent send"]="reads the agent inventory (herdr), which the suite fence refuses; its refusal names an agent"
  ["agent tail"]="reads the agent inventory (herdr), which the suite fence refuses"
  ["box budget"]="reads the live agent inventory (herdr), which the suite fence refuses"
  ["box build-slot"]="takes the box build lock; acts"
  ["box diag"]="box-wide diagnostics"
  ["box docker-safety"]="box-wide Docker check"
  ["box offload"]="runs a command in a sandbox; acts"
  ["box space"]="box-wide disk"
  ["box sweep-docker"]="deletes Docker objects; acts"
  ["checkpoint help"]="help"
  ["ci help"]="help"
  ["dash"]="starts the dashboard server; acts"
  ["decide answer"]="answers an owner decision by id; decision ids are box-wide"
  ["decide ask"]="files an owner question; box-wide, no --workspace"
  ["decide bridge"]="decision bridge; box-wide"
  ["decide confirm"]="acts on a decision by id; box-wide, no --workspace"
  ["decide defer"]="acts on a decision by id; box-wide, no --workspace"
  ["decide drop"]="acts on a decision by id; box-wide, no --workspace"
  ["decide help"]="help"
  ["decide list"]="lists decisions box-wide; reads herdr, which the suite fence refuses"
  ["decide migrate"]="rewrites decision records; acts"
  ["decide return"]="acts on a decision by id; box-wide, no --workspace"
  ["decide todo"]="files an owner to-do; box-wide, no --workspace"
  ["decide withdraw"]="acts on a decision by id; box-wide, no --workspace"
  ["doctor"]="box-wide health check"
  ["effects help"]="help"
  ["effects install"]="installs effects; acts"
  ["effects remove"]="removes effects; acts"
  ["effects status"]="box-wide effects state"
  ["gateway account"]="box-wide gateway accounts"
  ["gateway help"]="help"
  ["gateway install"]="installs the gateway; acts"
  ["gateway login"]="starts a login; acts"
  ["gateway logout"]="logs out; acts"
  ["gateway omp-scope"]="box-wide gateway scope"
  ["gateway pi-models"]="writes Pi model files; acts"
  ["gateway pools"]="box-wide gateway pools"
  ["gateway panel"]="box-wide gateway panel"
  ["gateway refresh"]="refreshes gateway tokens; acts"
  ["gateway rotate-key"]="rotates the gateway key; acts"
  ["gateway status"]="box-wide gateway status"
  ["gc"]="sweeps worktrees on the box; acts"
  ["help"]="help"
  ["here decide"]="role refusal: this pane is not an agent role, not a workspace one"
  ["here focus"]="role refusal: this pane is not an agent role, not a workspace one"
  ["here help"]="help"
  ["here inbox"]="role refusal: this pane is not an agent role, not a workspace one"
  ["here land"]="role refusal: this pane is not an agent role, not a workspace one"
  ["here mode"]="role refusal: this pane is not an agent role, not a workspace one"
  ["here restart"]="role refusal: this pane is not an agent role, not a workspace one"
  ["here review"]="role refusal: this pane is not an agent role, not a workspace one"
  ["here status"]="role refusal: this pane is not an agent role, not a workspace one"
  ["hermes get"]="role refusal: a Hermes token belongs to an agent's launch"
  ["hermes list"]="role refusal: a Hermes token belongs to an agent's launch"
  ["hermes send"]="role refusal: a Hermes token belongs to an agent's launch"
  ["image help"]="help"
  ["inbox help"]="help"
  ["inbox receipt"]="reads a receipt by id from the box's mailboxes; a bad id is a usage refusal"
  ["inbox watch"]="starts a long-running watcher; not run here"
  ["inbox whoami"]="answers 'unknown' as its value by design; no workspace named"
  ["inbox workspaces"]="lists the mailboxes; no workspace"
  ["inbox strays"]="lists the mailboxes no workspace is registered under; no workspace, and it reads only"
  ["learn help"]="help"
  ["pages bundle"]="publishes pages; acts"
  ["pages tunnel"]="opens a public tunnel; acts"
  ["pipeline help"]="help"
  ["plugins help"]="help"
  ["plugins install"]="installs plugins; acts"
  ["plugins list"]="box-wide plugins list"
  ["publish"]="publishes a page; acts"
  ["quota"]="box-wide quota"
  ["review help"]="help"
  ["sandbox"]="acts on providers and their sandboxes; a workspace is optional there"
  ["serve adopt"]="adopts a server; acts"
  ["serve list"]="lists servers; box-wide"
  ["serve request"]="names a server, not a workspace"
  ["serve start"]="starts a server; acts"
  ["serve stop"]="stops a server; acts"
  ["settings"]="box-wide settings"
  ["setup"]="installs cel; acts"
  ["shared"]="box-wide shared list"
  ["shellenv"]="prints the shell environment; no workspace"
  ["spike help"]="help"
  ["inbox append"]="a named mailbox is addressed by its name, registered or not: main's behaviour, which mail and the checkpoint tests depend on"
  ["inbox migrate"]="as inbox append: a named mailbox is addressed by name"
  ["inbox open"]="as inbox append: no name is the default mailbox; a named one is addressed by name"
  ["inbox prune"]="as inbox append: a named mailbox is addressed by name"
  ["inbox send"]="as inbox append: mail to a name not yet registered is queued, as on main"
  ["inbox wait"]="as inbox append: a wait on a mailbox not there yet is not trouble"
  ["bot"]="bot add x --workspace NOSUCHWS: the template check refuses first; no argument the test can name reaches the workspace check without a real template (cel bot templates lists them)"
  ["bots"]="same as bot: the template check refuses first"
  ["subagents"]="owner-only write: refuses with no terminal on stdin before the workspace check"
  ["steward"]="runs the steward pass; acts"
  ["store"]="box-wide mailbox store; its refusals name a mailbox, not a workspace"
  ["talk help"]="help"
  ["team help"]="help"
  ["update"]="installs cel updates; acts"
  ["version"]="prints the version"
  ["ws add"]="registers a workspace and may clone a repo; acts"
  ["ws list"]="lists the registered workspaces"
  ["ws new"]="interactive interview; acts"
)

_rsw_sets() { # <table value> -> one argument set per line, split on " ;; "
  local v="$1"
  while [[ "$v" == *" ;; "* ]]; do printf '%s\n' "${v%% ;; *}"; v="${v#* ;; }"; done
  printf '%s\n' "$v"
}

test_refusals_say_why() {
  local T; T="$(mktemp -d)"; mkdir -p "$T/home" "$T/xdg/data" "$T/xdg/config" "$T/xdg/cache" "$T/xdg/state" "$T/empty"
  printf 'workspaces: {}\n' > "$T/registry.yaml"
  source "$CEL_ROOT/tests/lib/rt-fixture.sh"
  export XDG_DATA_HOME="$T/xdg/data"
  rt_fixture_install || { echo "no runtime 2"; return 1; }

  local units unit alt json rc why label nunits=0
  local -a fails=() args cmd
  units="$(_rsw_units)" || { echo "cel's command list did not read"; return 1; }
  while IFS= read -r unit; do
    [ -n "$unit" ] || continue
    nunits=$((nunits+1))
    [ -z "${_RSW_SKIP[$unit]+x}" ] || continue
    if [ -z "${_RSW_NEED[$unit]+x}" ]; then
      fails+=("$unit: in neither table - classify it in tests/refusals-say-why.test.sh")
      continue
    fi
    while IFS= read -r alt; do
      for json in "" "--json"; do
        [ -z "$json" ] || [[ "$_RSW_JSON" == *"|$unit|"* ]] || continue
        read -r -a args <<<"$alt" || true
        args=("${args[@]//NOSUCHWS/nosuchws}")
        [ -z "$json" ] || args+=("--json")
        read -r -a cmd <<<"$unit" || true
        rc="$(_rsw_run "${cmd[@]}" "${args[@]}")"
        label="$unit${alt:+ $alt}${json:+ $json}"
        why="$(_rsw_check "$label" "$rc")"
        [ -z "$why" ] || fails+=("$why")
      done
    done < <(_rsw_sets "${_RSW_NEED[$unit]}")
    if [[ "$_RSW_STATE" == *"|$unit|"* ]]; then
      read -r -a cmd <<<"$unit" || true
      for alt in "" "--workspace nosuchws"; do
        read -r -a args <<<"$alt" || true
        rc="$(_rsw_run "${cmd[@]}" "${args[@]}" --json)"
        state="$(jq -r '.state // empty' "$T/out" 2>/dev/null || true)"
        [ "$rc" -ne 0 ] && [ "$state" = no_workspace ] \
          || fails+=("$unit${alt:+ $alt} --json: status $rc, state '$state' (want a status other than 0 and no_workspace)")
        # a hook reads the items of a count whatever its state
        [ "$unit" != "inbox count" ] || jq -e '.items == [] and .unread == 0' "$T/out" >/dev/null 2>&1 \
          || fails+=("$unit${alt:+ $alt} --json: no empty items and unread 0 in: $(head -c 200 "$T/out")")
      done
      if [ "$unit" = "inbox count" ]; then
        rc="$(_rsw_run inbox count --workspace nosuchws)"
        [ "$rc" -ne 0 ] && [ "$(cat "$T/out")" = 0 ] && grep -qi 'workspace' "$T/err" \
          || fails+=("inbox count --workspace nosuchws: status $rc, said '$(head -c 100 "$T/out")' (want a status other than 0, the number 0, and why on standard error)")
      fi
    fi
  done <<<"$units"

  if [ "${#fails[@]}" -gt 0 ]; then
    printf '  %s\n' "${fails[@]}"
    echo "${#fails[@]} refusal(s) not as wanted, of $nunits unit(s)"
    return 1
  fi
}
