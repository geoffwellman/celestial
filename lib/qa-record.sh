# shellcheck shell=bash
# THE QA RECORDING (`cel qa record <repo>#<n>`; the steward's qa_record step, qa_record_tick; the land wait,
# qa_wait_for_recording): a PR that changes a UI gets, at each head, a before and an after shot of its pages and a few
# seconds of video of the after page, in a real headless Chrome. The shots go where the dashboard's PR screens read a
# PR's visuals:
#
#   <ws>/.cel/reviews/pr-<n>/qa-auto-<repo>.shots/<page>-before-<head12>.png
#                                                 <page>-after-<head12>.png
#                                                 <page>-<head12>.webm
#   host state ${XDG_STATE_HOME:-~/.local/state}/cel/qa-record/ (_qa_status_file): the status (head, base, pages, status
#   ok|failed, why, commented), which the risk checkpoint reads; no agent may write it
#
# The dashboard matches the PR number and repo in qa-auto-<repo>.shots or qa-review-<length>-<repo>-<focus>.shots.
#
# The before is the PR's merge base with its base branch, the after its head: each served by a cel serve preview of its
# own (lib/preview.sh _preview_serve_at), so the PR's own preview is not touched. A recording that fails - a page that
# does not load, answers with an error, or draws nothing; a repo with no preview - says so on the PR, with why, and keeps
# no visuals for that head. Only the visuals of the newest recorded head stay in the folder. A PR that changes no UI
# records nothing.
#
# The repo declares its pages beside its preview (workspace.yaml):
#
#   repos:
#     - name: widget
#       preview:
#         cmd:   "python3 -m http.server {port} --bind {host}"
#         url:   "http://{host}:{port}"
#         setup: "bun install --frozen-lockfile"     # optional; runs through `cel box build-slot`
#         pages:                                     # optional; default one page, "/"
#           - { name: home,  path: /,       when: [app/src/screens/Home.tsx], default: true }
#           - { name: risk,  path: /risk,   when: [app/src/screens/Risk.tsx], default: true }
#           - { name: rail,  path: /rail }             # no when, no default: a plain default page
#
# A path may hold one `#` for a hash-routed screen (/admin#tune/x); no host, space, control character, `..` or leading `//`
# is allowed, and each side's preview is its own origin, so the recorder visits a hash route like any other URL.
#
# SCREENS BEHIND A SIGN-IN. A `signin:` in the preview block says how the recorder signs in before it films:
#
#         signin:
#           env:   { APP_PASSWORD: "{secret}" }      # what tells the app about the test login
#           seed:  "bun scripts/add-user.ts"         # optional: makes the account; it reads $CEL_SIGNIN_USER and $CEL_SIGNIN_SECRET
#           path:  /login                            # optional, default /
#           steps:                                   # in order: fill, click or wait, each on a CSS selector
#             - { fill: "#password", with: "{secret}" }
#             - { click: "button[type=submit]" }
#           done:  "nav.account"                     # an element only a signed-in page has
#
# THE LOGIN IS THE RECORDER'S ALONE. {user} and {secret} are made for one recording, given to its two previews and its
# browser and nothing else, and end with them: a plain `cel serve preview` never has them. Those previews are told to listen
# on this machine only ({host} is 127.0.0.1); an app that listens wider anyway can be opened from another device, but not
# signed in to with this login. Its data is the preview's own and its HOME is empty; the browser reaches no other machine, so
# a real account service cannot answer. cel puts the secret on no command line and in no status, log or comment, and does not
# film a page whose text shows it (tools/qa-record/record.mjs).
#
# On Forgejo a PR of another author (a stranger's) is not recorded: its code never runs on this box. GitHub is unchanged.
# A page's path is taken from the preview's origin. A page with `when` is shot when a changed file matches one of its
# globs; when no page matches, the defaults (`default: true`, or a page with no `when`) are shot. At most four pages a
# PR, in declared order (tools/qa-record/pages.py). The UI decision is the risk checkpoint's own (tools/checkpoint,
# read through tools/qa-record/ui_files.py). The steward starts a recording detached and never waits for it; one runs
# at a time box-wide (the lock below), and a head is checked once: a PR that changes no UI is marked checked and left.
# `cel pr land` waits (bounded) for a recording of its head that is running, and says so.
[ -n "${_CEL_QA_RECORD:-}" ] && return 0
_CEL_QA_RECORD=1
# shellcheck source=lib/common.sh
. "${BASH_SOURCE[0]%/*}/common.sh"
# shellcheck source=lib/registry.sh
. "${BASH_SOURCE[0]%/*}/registry.sh"
# shellcheck source=lib/workspace.sh
. "${BASH_SOURCE[0]%/*}/workspace.sh"
# shellcheck source=lib/preview.sh
. "${BASH_SOURCE[0]%/*}/preview.sh"
# shellcheck source=lib/forge.sh
. "${BASH_SOURCE[0]%/*}/forge.sh"
# shellcheck source=lib/checkpoint.sh
. "${BASH_SOURCE[0]%/*}/checkpoint.sh"

_QA_UNIT=cel-qa-record
_QA_VIEW_W=1280
_QA_VIEW_H=800

_QA_DIR_REL=.cel/qa-record
_qa_dir()          { printf '%s/%s' "$1" "$_QA_DIR_REL"; }                                       # <wsdir>
_qa_shots()        { printf '%s/.cel/reviews/pr-%s/qa-auto-%s.shots' "$1" "$3" "$2"; }           # <wsdir> <repo> <pr>
# A PR's checked mark (the head it was last looked at, when it holds no UI): its path into _QA_CHECKED_PATH, with no process.
_qa_checked_path() { _QA_CHECKED_PATH="$1/$_QA_DIR_REL/$2-pr-$3.checked"; }                     # <wsdir> <repo> <pr>
_qa_checked_file() { _qa_checked_path "$@"; printf '%s' "$_QA_CHECKED_PATH"; }                  # <wsdir> <repo> <pr>
_qa_log_file()     { printf '%s/%s-pr-%s.log' "$(_qa_dir "$1")" "$2" "$3"; }                     # <wsdir> <repo> <pr>
# the running marker: "<head> <pid>" while this PR's recording of that head runs; removed when the recording ends
_qa_running_file() { printf '%s/%s-pr-%s.running' "$(_qa_dir "$1")" "$2" "$3"; }                 # <wsdir> <repo> <pr>
_qa_lock_file()    { printf '%s/cel/qa-record.lock' "${XDG_STATE_HOME:-$HOME/.local/state}"; }
# the cel serve name of one side's preview: a plain preview's name is never this one, and no QA focus is set on it
_qa_name()         { local r; r="$(printf '%s' "$1" | tr -c 'A-Za-z0-9_.-' '-')"; printf 'preview-%s-pr%s-rec-%s' "${r:0:20}" "$2" "$3"; }
_qa_origin()       { sed -E 's#^(https?://[^/]+).*#\1#' <<<"$1"; }

# Once its origin answers at all (any status): the page itself is judged by the recorder. A preview whose setup waits
# its turn in the build slot can take a while to answer, hence the bound (CEL_QA_UP_WAIT_SECS, default 15 min).
_qa_wait_up() { # <url> [seconds]
  local o i code=000
  o="$(_qa_origin "$1")/"
  for ((i = 0; i < ${2:-900}; i++)); do
    code="$(curl -s -o /dev/null -m 3 -w '%{http_code}' "$o" 2>/dev/null || true)"
    case "$code" in [1-5]??) return 0 ;; esac
    sleep 1
  done
  return 1
}

# The PR's comment, tried twice. Prints true once it is posted, false when it is not - and says so on stderr.
_qa_say() { # <wsdir> <repo> <pr> <body>
  local i
  for i in 1 2; do
    if forge_pr_comment "$1" "$2" "$3" "$4" >/dev/null 2>&1; then printf true; return 0; fi
    sleep 3
  done
  c_warn "qa record: could not comment on $2#$3 - its outcome is in $(_qa_status_file "$1" "$2" "$3")" >&2
  printf false
}

# The status, whole and atomic: a reader never sees half of it. It is host state (_qa_status_file), written under umask 077.
_qa_write_record() { # <wsdir> <repo> <pr> <json>
  local f tmp
  f="$(_qa_status_file "$1" "$2" "$3")"
  (umask 077 && mkdir -p -- "${f%/*}") || return 1
  tmp="$(mktemp -- "${f%/*}/.status.XXXXXX")" && printf '%s\n' "$4" > "$tmp" && mv -f -- "$tmp" "$f" \
    || { rm -f -- "$tmp"; return 1; }
}

# The folder keeps the visuals of one head: those of <keep-head12>, or none when it is empty.
_qa_clear_visuals() { # <shots> [keep-head12]
  local f base
  for f in "$1"/*; do
    [ -f "$f" ] || continue
    base="${f##*/}"
    if [ -n "${2:-}" ] && [[ "$base" == *-"$2".* ]]; then continue; fi
    rm -f -- "$f"
  done
}

# A failed recording: said on the PR with why, the visuals of the head removed, the status written.
_qa_fail() { # <wsdir> <repo> <pr> <head> <stage> <why> -> 1
  local wsdir="$1" repo="$2" pr="$3" head="$4" stage="$5" why="$6" commented
  _qa_clear_visuals "$(_qa_shots "$wsdir" "$repo" "$pr")"
  commented="$(_qa_say "$wsdir" "$repo" "$pr" "QA recording at ${head:0:12} failed: $why. No automated shots or video are kept for this head.")"
  _qa_write_record "$wsdir" "$repo" "$pr" "$(jq -nc --arg repo "$repo" --argjson pr "$pr" --arg head "$head" --arg stage "$stage" \
    --arg why "$why" --arg at "$(date -u +%FT%TZ)" --argjson commented "$commented" \
    '{repo: $repo, pr: $pr, head: $head, status: "failed", stage: $stage, why: $why, at: $at, commented: $commented}')" || true
  c_err "qa record: $repo#$pr at ${head:0:12} failed - $why" >&2
  return 1
}

# The repo's pages as [{name, path, when?, default?}] - one to 32 declared, each a short lowercase name (not "before" or
# "after"), a path from "/", its `when` globs and its `default` flag. Nothing printed, and a failure, when they are not.
_qa_pages() { # <wsdir> <repo>
  _yqr -c --arg n "$2" '.repos // [] | map(select(.name == $n))[0].preview.pages // [{path: "/"}]
    | to_entries | map(.value + {name: (.value.name // "page-\(.key + 1)")})' "$1/workspace.yaml" 2>/dev/null \
  | jq -ce 'if type == "array" and length >= 1 and length <= 32 and all(.[];
      (.name | type == "string" and test("^[a-z0-9][a-z0-9-]{0,30}$") and (test("before|after") | not))
      and (.path | type == "string" and test("^/[A-Za-z0-9._~/?=&%+-]*(#[A-Za-z0-9._~/?=&%+-]*)?$")
           and (test("\\.\\.|%2e|^//"; "i") | not))
      and ((.when // []) | type == "array" and all(.[]; type == "string"))
      and ((.default // false) | type == "boolean"))
    then . else error("pages") end' 2>/dev/null
}

# The pages this PR's recording shoots: `pages` (JSON, from _qa_pages) against the PR's changed paths (one per line).
_qa_select_pages() { # <pages-json> <changed-paths-text>
  local files
  files="$(mktemp)" || return 1
  printf '%s\n' "$2" > "$files"
  printf '%s' "$1" | python3 "$CEL_ROOT/tools/qa-record/pages.py" "$files"
  local rc=$?
  rm -f -- "$files"
  return "$rc"
}

# The PR's UI paths out of its changed paths (one per line): the risk checkpoint's rule, with the product's overlay.
_qa_ui_of() { # <wsdir> <repo> <changed-paths-text>
  local overlay
  overlay="$(checkpoint_overlay "$1" "$(ws_product_of_repo "$1" "$2")" 2>/dev/null)" || overlay=null
  printf '%s\n' "$3" | python3 "$CEL_ROOT/tools/qa-record/ui_files.py" "${overlay:-null}"
}

# The PR's UI paths, one per line.
_qa_ui_files() { # <wsdir> <repo> <pr>
  local files
  files="$(forge_pr_files "$1" "$2" "$3")" || return 1
  _qa_ui_of "$1" "$2" "$(jq -r '.files[]' <<<"$files")"
}

# A password for one recording: letters of both cases, digits and a dash, 52 characters (a bcrypt password may hold 72).
_qa_secret() { local s; s="$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')"; [ "${#s}" = 48 ] && printf 'Rec-%s' "$s"; }

# THE VERDICT of a capture's pages: each page's comparison (record.mjs: same, changed, unjudged with its cause, or failed with
# why) as the names of each kind, and the one sentence the PR and the card say. Changed pages come first in the sentence; an
# equal page is named as equal; an unjudged one with its cause; a comparison that failed is said in its own sentence and
# changes nothing else.
_qa_verdict() { # <pages JSON> -> {changed, same, unjudged, failed: [{name, why}], text}
  jq -c '
    (map(select(.compare.state == "changed") | .name)) as $c
    | (map(select(.compare.state == "same") | .name)) as $s
    | (map(select(.compare.state == "unjudged") | .name)) as $u
    | (map(select(.compare.state == "unjudged") | {name, cause: (.compare.cause // "moving"), line: (.compare.numbers.line // "")})) as $ju
    | ($ju | map(select(.cause == "moving") | .name)) as $um
    | (map(select(.compare.state == "unjudged" and .compare.cause == "words")
        | (.compare.words | (.after // 0) - (.before // 0)) as $d
        | "\(.name) (\(if $d > 0 then "new" elif $d < 0 then "gone" else "moved" end): \(.compare.words.line // ""))")) as $uw
    | ($ju | map(select(.cause == "numbers"))) as $un
    | ($ju | map(select(.cause == "control") | .name)) as $uc
    | (map(select(.compare.state == "failed") | {name, why: ((.compare.why // "unknown") | sub("\\.$"; ""))})) as $f
    | {changed: $c, same: $s, unjudged: $u, failed: $f,
       text: ([
         (if ($c | length) > 0 then "Changed: \($c | join(", "))." + (if ($s | length) > 0 then " Equal: \($s | join(", "))." else "" end) else "" end),
         (if ($c | length) == 0 and ($s | length) > 0 then "No visible difference on these pages: \($s | join(", "))." else "" end),
         (if ($uw | length) > 0 then "Only words differ: \($uw | join(", "))." else "" end),
         (if ($um | length) > 0 then "Changes by itself: \($um | join(", "))." else "" end),
         (if ($un | length) > 0 then "Only numbers differ: \([$un[] | "\(.name) (\(.line))"] | join(", "))." else "" end),
         (if ($uc | length) > 0 then "Could not be checked against a second look: \($uc | join(", "))." else "" end)
       ] + ($f | map("The comparison could not be made for \(.name): \(.why).")))
       | map(select(. != "")) | join(" ")}' <<<"$1"
}

# THE ASK (a2): a PR head whose screen code changed and whose every page is the same asks its builder ONCE, by the way cel mails
# the product's agent (`cel inbox send`, from the steward): a picture of the state that changed (cel qa shots <repo>#<n>
# --head <head> <image>), or one line why there is nothing to see (--why). Asked once for a head: a marker in the workspace's
# qa-record folder names the last one asked, so a head recorded again is not asked again and a later one is, since what was sent for
# an older head does not count for it. A send that fails leaves no marker, so the next recording asks. A head whose builder has sent
# either already is not asked.
_qa_mail() { "${CEL_QA_MAIL_CMD:-$CEL_ROOT/bin/cel}" inbox send "$@"; }
# Kept by tools/qa-record/builder_shots.py, and read for the PR's card by the same names (tools/dash/pulls.mjs).
_qa_builder_answered() { # <wsdir> <repo> <pr> <head> -> 0 when that head has its builder's line or a picture
  local kept="$1/.cel/reviews/pr-$3/qa-builder-$2" f
  [ ! -s "$kept.why-$4.txt" ] || return 0
  [ ! -L "$kept.shots" ] || return 1
  for f in "$kept.shots"/[0-9][0-9]-"$4".{png,jpg,webp}; do [ ! -f "$f" ] || return 0; done
  return 1
}
_qa_ask_builder() { # <wsdir> <repo> <pr> <head>
  local wsdir="$1" repo="$2" pr="$3" head="$4" owner marker ws msg
  marker="$(_qa_dir "$wsdir")/$repo-pr-$pr.asked"
  if [ "$(cat "$marker" 2>/dev/null)" = "$head" ]; then return 0; fi
  if _qa_builder_answered "$wsdir" "$repo" "$pr" "$head"; then
    c_ok "qa record: the builder of $repo#$pr has sent a picture or a line for this head already - not asked"; return 0
  fi
  ws="$(ws_name "$wsdir")"
  owner="$(ws_repo_pr_owner "$wsdir" "$repo")"
  msg="QA: $repo#$pr changes a screen, and no page of its recording at ${head:0:12} shows what changed. If the change shows somewhere else, send a picture of the state that changed: cel qa shots $repo#$pr --head $head <image.png>. If there is nothing to see, send one line why: cel qa shots $repo#$pr --head $head --why \"<line>\". This is asked once for each head that has neither."
  if _qa_mail "$owner" "$msg" --from steward --workspace "$ws" --kind status >/dev/null 2>&1; then
    mkdir -p -- "$(_qa_dir "$wsdir")" && printf '%s\n' "$head" > "$marker"
    c_ok "qa record: asked $owner for a picture or a line for $repo#$pr"
  else
    c_warn "qa record: could not ask $owner for a picture or a line for $repo#$pr - the next recording asks"
  fi
  return 0
}

_qa_mark_checked() { # <wsdir> <repo> <pr> <head>: this head was looked at and holds no UI
  mkdir -p -- "$(_qa_dir "$1")" && printf '%s\n' "$4" > "$(_qa_checked_file "$1" "$2" "$3")"
}

# Both previews of a recording, stopped and removed. Quiet when there is none.
_qa_teardown() { # <wsdir> <repo> <pr>: every preview of this recording, the control's too (one a killed recording left)
  local side
  _qa_control_stop "$2" "$3"
  for side in base head; do
    _preview_teardown "$(_qa_name "$2" "$3" "$side")" >/dev/null 2>&1 \
      || c_warn "qa record: could not stop the $side preview of $2#$3 - cel serve stop $(_qa_name "$2" "$3" "$side") ends it" >&2
  done
}

# THE CONTROL (b280): the before commit a second time, on a preview of its own. It is started only when a page differs, and
# stopped by its exact pid on every way out (the control pass, a failure, a TERM, INT or HUP while it runs). The base's and
# the head's previews stay up until it is done: the differing pages are recorded on all three.
_qa_control_name() { _qa_name "$1" "$2" control; }
_qa_control_start() { # <wsdir> <repo> <pr> <slug> <repodir> <merge-base> <log> <user> <secret> -> the control's url, or nothing
  local name url
  name="$(_qa_control_name "$2" "$3")"
  ( CEL_PREVIEW_SETUP_IN_SLOT=1 _preview_serve_at "$1" "$2" "$3" "$4" "$5" "$name" "$6" 0 3600 0 "" "$8" "$9" ) >>"$7" 2>&1 || return 1
  url="$(jq -r '.urls[0] // ""' "$(_preview_meta "$name")" 2>/dev/null)"
  [ -n "$url" ] || return 1
  _qa_wait_up "$url" "${CEL_QA_UP_WAIT_SECS:-900}" || return 1
  printf '%s\n' "$url"
}
_qa_control_stop() { # <repo> <pr>: the control preview removed, and its process stopped by its exact pid
  local name pid
  name="$(_qa_control_name "$1" "$2")"
  pid="$(jq -r '.pid // empty' "$(_serve_file "$name")" 2>/dev/null || true)"
  _preview_teardown "$name" >/dev/null 2>&1 || c_warn "qa record: could not stop the control preview of $1#$2 - cel serve stop $name ends it" >&2
  if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then kill "$pid" 2>/dev/null || true; fi
}
# THE CONTROL PASS (b280): the pages that differ are recorded once more, against the before commit's control, and judged
# against it (record.mjs judgeAgainstControl). No page differs: nothing is started. A control that cannot start leaves those
# pages unjudged with the reason. Uses the recording's slug, repodir, merge-base, sign-in and log (dynamic scope).
# <wsdir> <repo> <pr> <pages JSON> <config JSON> <log> -> the pages JSON, those pages replaced, on stdout.
_qa_control_pass() {
  local wsdir="$1" repo="$2" pr="$3" pages="$4" cfgjson="$5" log="$6" names ctl why cfg2 out json rc pages2
  # every changed page is shot against the control again: its own moving parts are told apart in the recorder
  names="$(jq -c '[.[] | select(.compare.state == "changed") | .name]' <<<"$pages")"
  if [ "$(jq 'length' <<<"$names")" = 0 ]; then printf '%s' "$pages"; return 0; fi
  # the trap is set before the control starts: a TERM while it waits to come up stops it too, with the other two
  trap '_qa_teardown "$wsdir" "$repo" "$pr"; trap - TERM INT HUP; exit 143' TERM INT HUP
  ctl="$(_qa_control_start "$wsdir" "$repo" "$pr" "$slug" "$repodir" "$mb" "$log" "$user" "$secret")" || ctl=""
  if [ -z "$ctl" ]; then
    trap - TERM INT HUP
    why="the control could not start (log $log)"
    jq -c --argjson n "$names" --arg why "$why" 'map(if (.name as $x | $n | any(. == $x)) then .compare = {state: "unjudged", cause: "control", why: $why} else . end)' <<<"$pages"
    return 0
  fi
  cfg2="$(mktemp -- "$(_qa_dir "$wsdir")/.control.XXXXXX")" || cfg2=""
  if [ -n "$cfg2" ]; then
    jq -c --argjson n "$names" --arg co "$(_qa_origin "$ctl")" \
      'def there: $co + sub("^https?://[^/]+"; "");
       .pages = (.pages | map(select(.name as $x | $n | any(. == $x)) | . + {control: (.before | there)}))
       | if .signin then .signin.control = (.signin.before | there) else . end' <<<"$cfgjson" > "$cfg2"
    out="$(CEL_SIGNIN_USER="$user" CEL_SIGNIN_SECRET="$secret" _qa_capture "$cfg2" "$log")"; rc=$?
    rm -f -- "$cfg2"
  else
    out=""; rc=1
  fi
  _qa_control_stop "$repo" "$pr"
  trap - TERM INT HUP
  json="$(tail -n 1 <<<"$out")"
  if [ "$rc" -ne 0 ] || [ "$(jq -r '.ok // false' <<<"$json" 2>/dev/null)" != true ]; then
    why="the control recording failed: $(jq -r '.why // "the recorder stopped"' <<<"$json" 2>/dev/null || echo "the recorder stopped")"
    jq -c --argjson n "$names" --arg why "$why" 'map(if (.name as $x | $n | any(. == $x)) then .compare = {state: "unjudged", cause: "control", why: $why} else . end)' <<<"$pages"
    return 0
  fi
  pages2="$(jq -c '.pages' <<<"$json")"
  jq -c --argjson n "$names" --argjson p2 "$pages2" \
    'map(. as $pg | if ($n | any(. == $pg.name)) then ($p2 | map(select(.name == $pg.name)) | .[0] // $pg) else $pg end)' <<<"$pages"
}
# THE OWED RULE: the builder is asked when no page changed or failed and at least one page is same or unjudged. The dashboard's
# cards say what was given by the same rule (tools/dash/pulls.mjs qaOwed); tests/qa-owed-cases.json pins both on one table.
_qa_owed() { jq -e '((.same // [] | length) > 0 or (.unjudged // [] | length) > 0) and ((.changed // [] | length) == 0) and ((.failed // [] | length) == 0)' <<<"$1" >/dev/null; }

# THE RECORDING OF ONE PR HEAD. 0: recorded, or nothing to record (not open, moved on, no UI); 1: failed, and said on
# the PR; 2: could not run (the lock is held, the forge cannot be read) - nothing written, the next tick tries again.
qa_record_pr() { # <wsdir> <repo> <pr> [expected-head]
  local wsdir="$1" repo="$2" pr="$3" rc=0
  [[ "$pr" =~ ^[0-9]+$ ]] || { c_err "qa record: $pr is not a PR number" >&2; return 2; }
  mkdir -p -- "$(_qa_dir "$wsdir")" "$(dirname -- "$(_qa_lock_file)")" || return 2
  exec 9>>"$(_qa_lock_file)" || return 2
  flock -n 9 || { exec 9>&-; c_warn "qa record: another QA recording is running - $repo#$pr waits for a later tick" >&2; return 2; }
  _qa_record_body "$wsdir" "$repo" "$pr" "${4:-}" || rc=$?
  rm -f -- "$(_qa_running_file "$wsdir" "$repo" "$pr")"
  exec 9>&-
  return "$rc"
}

_qa_record_body() { # <wsdir> <repo> <pr> <expected-head>
  local wsdir="$1" repo="$2" pr="$3" want="$4" view state head base files ui author
  view="$(forge_pr_view "$wsdir" "$repo" "$pr")" || { c_err "qa record: cannot read $repo#$pr from its forge" >&2; return 2; }
  state="$(jq -r '.state // ""' <<<"$view")"; head="$(jq -r '.head_sha // ""' <<<"$view")"; base="$(jq -r '.base_ref // ""' <<<"$view")"
  if [ "$state" != open ]; then c_ok "qa record: $repo#$pr is ${state:-unreadable} - nothing to record"; return 0; fi
  [[ "$head" =~ ^[0-9a-f]{40}$ ]] || { c_err "qa record: $repo#$pr names no head commit" >&2; return 2; }
  if [ -n "$want" ] && [ "$head" != "$want" ]; then
    c_ok "qa record: $repo#$pr is at ${head:0:12}, not ${want:0:12} - the next tick records the new head"; return 0
  fi
  author="$(jq -r '.author // ""' <<<"$view")"
  _preview_ours "$wsdir" "$repo" "$author" \
    || { c_ok "qa record: $repo#$pr was opened by '${author:-?}', not this workspace's account nor an author repos[].pr_authors lists - its code does not run on this box, so nothing is recorded"; return 0; }
  files="$(forge_pr_files "$wsdir" "$repo" "$pr")" || { c_err "qa record: cannot read $repo#$pr's changed files" >&2; return 2; }
  files="$(jq -r '.files[]' <<<"$files")"
  ui="$(_qa_ui_of "$wsdir" "$repo" "$files")"
  if [ -z "$ui" ]; then
    _qa_mark_checked "$wsdir" "$repo" "$pr" "$head"
    c_ok "qa record: $repo#$pr changes no UI at ${head:0:12} - nothing to record"; return 0
  fi
  printf '%s %s\n' "$head" "$$" > "$(_qa_running_file "$wsdir" "$repo" "$pr")"
  _qa_record_ui "$wsdir" "$repo" "$pr" "$head" "$base" "$files"
}

# THE CAPTURE: tools/qa-record/record.mjs, bounded. Its output is the one JSON line; its stderr goes to the PR's log. The
# box's recording lock is descriptor 9 here: the recorder and the Chrome it starts must not inherit it, or a Chrome left
# behind by a killed recorder would hold the lock for every later PR (9>&- closes it for them).
_qa_capture() { # <config> <log>
  timeout -k 10 600 node "$CEL_ROOT/tools/qa-record/record.mjs" "$1" 9>&- 2>>"$2"
}

# A UI head's recording: two previews, the capture, the outcome on the PR. Every path that starts a preview stops it.
_qa_record_ui() { # <wsdir> <repo> <pr> <head> <base> <changed-paths-text>
  local wsdir="$1" repo="$2" pr="$3" head="$4" base="$5" changed="$6"
  local tag repodir slug pages chosen mb log shots name_b name_h base_url head_url cfg cfgjson out json rc secs commented n bad verdict
  local signin user="" secret="" signed=""
  tag="${head:0:12}"; repodir="$wsdir/repos/$repo"; shots="$(_qa_shots "$wsdir" "$repo" "$pr")"
  log="$(_qa_log_file "$wsdir" "$repo" "$pr")"; secs="${CEL_QA_SECONDS:-4}"
  name_b="$(_qa_name "$repo" "$pr" base)"; name_h="$(_qa_name "$repo" "$pr" head)"
  [ -n "$(ws_repo_preview "$wsdir" "$repo" cmd)" ] \
    || { _qa_fail "$wsdir" "$repo" "$pr" "$head" preview "no preview declared for $repo - add a preview: block (cmd, url, optional pages) under $repo in workspace.yaml so its UI PRs get a QA recording"; return 1; }
  bad="$(ws_repo_preview_unknown "$wsdir" "$repo" say 2>/dev/null)"
  [ -z "$bad" ] || { _qa_fail "$wsdir" "$repo" "$pr" "$head" preview "the preview block has key(s) cel does not read: $(_preview_lines "$bad")"; return 1; }
  bad="$(ws_repo_preview_signin_faults "$wsdir" "$repo" 2>/dev/null)" && signin="$(ws_repo_preview_signin "$wsdir" "$repo" 2>/dev/null)" \
    || { _qa_fail "$wsdir" "$repo" "$pr" "$head" signin "the preview's sign-in could not be read from workspace.yaml"; return 1; }
  [ -z "$bad" ] || { _qa_fail "$wsdir" "$repo" "$pr" "$head" signin "$(_preview_lines "$bad")"; return 1; }
  if [ -n "$signin" ]; then
    secret="$(_qa_secret)" || { _qa_fail "$wsdir" "$repo" "$pr" "$head" signin "could not make a test login"; return 1; }
    user="recorder@example.invalid"; signed=", signed in with a test login made for this recording"
  fi
  pages="$(_qa_pages "$wsdir" "$repo")" \
    || { _qa_fail "$wsdir" "$repo" "$pr" "$head" pages "the preview's pages must be one to 32 declared, each with a short lowercase name and a path from /, and any when is a list of globs"; return 1; }
  chosen="$(_qa_select_pages "$pages" "$changed")" \
    || { _qa_fail "$wsdir" "$repo" "$pr" "$head" pages "cannot choose the pages this PR's recording shoots"; return 1; }
  c_ok "qa record: $repo#$pr shoots $(jq -r '[.[].name] | join(", ")' <<<"$chosen")"
  slug="$(_preview_slug "$wsdir" "$repo")" \
    || { _qa_fail "$wsdir" "$repo" "$pr" "$head" slug "cannot tell which forge $repo is"; return 1; }
  git -C "$repodir" -c maintenance.auto=false fetch -q origin "+refs/pull/$pr/head:refs/cel/qa-record/$repo-pr$pr" 2>/dev/null \
    && git -C "$repodir" -c maintenance.auto=false fetch -q origin "+refs/heads/$base:refs/cel/qa-record/$repo-pr$pr-base" 2>/dev/null \
    || { _qa_fail "$wsdir" "$repo" "$pr" "$head" fetch "could not fetch $slug#$pr or its base $base from its origin"; return 1; }
  if [ "$(git -C "$repodir" rev-parse -q --verify "refs/cel/qa-record/$repo-pr$pr^{commit}" 2>/dev/null)" != "$head" ]; then
    c_ok "qa record: $repo#$pr moved while it was fetched - the next tick records the new head"; return 0
  fi
  mb="$(git -C "$repodir" merge-base "$head" "refs/cel/qa-record/$repo-pr$pr-base" 2>/dev/null)" || mb=""
  [ -n "$mb" ] || { _qa_fail "$wsdir" "$repo" "$pr" "$head" merge-base "the PR has no merge base with $base"; return 1; }

  # THE SETUP RUNS THROUGH THE BUILD SLOT (CEL_PREVIEW_SETUP_IN_SLOT, lib/preview.sh): a preview's install is a build
  _qa_teardown "$wsdir" "$repo" "$pr"
  ( CEL_PREVIEW_SETUP_IN_SLOT=1 _preview_serve_at "$wsdir" "$repo" "$pr" "$slug" "$repodir" "$name_b" "$mb" 0 3600 0 "" "$user" "$secret" ) >>"$log" 2>&1 \
    || { _qa_teardown "$wsdir" "$repo" "$pr"; _qa_fail "$wsdir" "$repo" "$pr" "$head" serve "could not start the preview of the base (log $log)"; return 1; }
  base_url="$(jq -r '.urls[0] // ""' "$(_preview_meta "$name_b")")"
  _qa_wait_up "$base_url" "${CEL_QA_UP_WAIT_SECS:-900}" \
    || { _qa_teardown "$wsdir" "$repo" "$pr"; _qa_fail "$wsdir" "$repo" "$pr" "$head" serve "the preview of the base did not answer in time"; return 1; }
  ( CEL_PREVIEW_SETUP_IN_SLOT=1 _preview_serve_at "$wsdir" "$repo" "$pr" "$slug" "$repodir" "$name_h" "$head" 0 3600 0 "" "$user" "$secret" ) >>"$log" 2>&1 \
    || { _qa_teardown "$wsdir" "$repo" "$pr"; _qa_fail "$wsdir" "$repo" "$pr" "$head" serve "could not start the preview of the head (log $log)"; return 1; }
  head_url="$(jq -r '.urls[0] // ""' "$(_preview_meta "$name_h")")"
  _qa_wait_up "$head_url" "${CEL_QA_UP_WAIT_SECS:-900}" \
    || { _qa_teardown "$wsdir" "$repo" "$pr"; _qa_fail "$wsdir" "$repo" "$pr" "$head" serve "the preview of the head did not answer in time"; return 1; }

  (umask 077 && mkdir -p -- "$shots") || { _qa_teardown "$wsdir" "$repo" "$pr"; c_err "qa record: cannot make $shots" >&2; return 1; }
  cfg="$(mktemp -- "$(_qa_dir "$wsdir")/.config.XXXXXX")" || { _qa_teardown "$wsdir" "$repo" "$pr"; return 1; }
  # the page clock of this recording: one moment for the before, the after and the control (record.mjs clockScript)
  local clock; clock="$(( $(date +%s) * 1000 ))"
  jq -n --arg shots "$shots" --arg tag "$tag" --argjson secs "$secs" --argjson w "$_QA_VIEW_W" --argjson h "$_QA_VIEW_H" \
    --arg bo "$(_qa_origin "$base_url")" --arg ho "$(_qa_origin "$head_url")" --argjson pages "$chosen" --argjson signin "${signin:-null}" \
    --argjson clock "$clock" \
    '{shots: $shots, tag: $tag, seconds: $secs, width: $w, height: $h, clock: $clock,
      pages: ($pages | map({name: .name, before: ($bo + .path), after: ($ho + .path)}))}
      + (if $signin == null then {} else {signin: ($signin | {steps, done, before: ($bo + .path), after: ($ho + .path)})} end)' > "$cfg"
  out="$(CEL_SIGNIN_USER="$user" CEL_SIGNIN_SECRET="$secret" _qa_capture "$cfg" "$log")"; rc=$?
  cfgjson="$(cat -- "$cfg" 2>/dev/null)"
  rm -f -- "$cfg"
  json="$(tail -n 1 <<<"$out")"
  if [ "$rc" -ne 0 ] || [ "$(jq -r '.ok // false' <<<"$json" 2>/dev/null)" != true ]; then
    _qa_teardown "$wsdir" "$repo" "$pr"
    local why stage
    why="$(jq -r '.why // empty' <<<"$json" 2>/dev/null)"; stage="$(jq -r '.stage // "capture"' <<<"$json" 2>/dev/null)"
    [ -n "$why" ] || { why="the recorder stopped with exit $rc"; stage=capture; }
    [ -z "$secret" ] || why="${why//"$secret"/***}"
    _qa_fail "$wsdir" "$repo" "$pr" "$head" "$stage" "$why"
    return 1
  fi
  n="$(jq '.pages | length' <<<"$json")"
  pages="$(_qa_control_pass "$wsdir" "$repo" "$pr" "$(jq -c '.pages' <<<"$json")" "$cfgjson" "$log")"
  _qa_teardown "$wsdir" "$repo" "$pr"
  verdict="$(_qa_verdict "$pages")"
  _qa_clear_visuals "$shots" "$tag"
  commented="$(_qa_say "$wsdir" "$repo" "$pr" "QA recording at $tag (cel): $n page(s) loaded and drew something$signed. $(jq -r .text <<<"$verdict") Pages loaded; nobody judged how they look. Kept beside the work for the dashboard's pull requests screen; nothing is uploaded, GitHub cannot show it in a comment.")"
  if _qa_owed "$verdict"; then
    _qa_ask_builder "$wsdir" "$repo" "$pr" "$head"
  fi
  _qa_write_record "$wsdir" "$repo" "$pr" "$(jq -nc --arg repo "$repo" --argjson pr "$pr" --arg head "$head" --arg base "$mb" \
    --argjson pages "$pages" --argjson verdict "$(jq -c 'del(.text)' <<<"$verdict")" --arg text "$(jq -r .text <<<"$verdict")" \
    --argjson secs "$secs" --arg at "$(date -u +%FT%TZ)" --argjson commented "$commented" \
    '{repo: $repo, pr: $pr, head: $head, base: $base, status: "ok", pages: $pages, verdict: $verdict, text: $text,
      seconds: $secs, at: $at, commented: $commented}')" \
    || { c_err "qa record: could not write the QA status of $repo#$pr" >&2; return 1; }
  c_ok "qa record: $repo#$pr at $tag recorded - $n page(s) in $shots"
}

# THE LAND WAIT (lib/solo.sh cmd_solo_land): a recording of this head that is running is waited for, bounded
# (CEL_QA_LAND_WAIT_SECS, default 10 min), and said; then land goes on either way. Nothing running: nothing said.
_qa_running_at() { # <marker> <head>: the marker names this head and the recording's process is alive
  local h p
  [ -f "$1" ] || return 1
  { read -r h p; } < "$1"
  [ "$h" = "$2" ] && [ -n "$p" ] && kill -0 "$p" 2>/dev/null
}
qa_wait_for_recording() { # <wsdir> <repo> <pr> <head>
  local marker max="${CEL_QA_LAND_WAIT_SECS:-600}" waited=0 st
  marker="$(_qa_running_file "$1" "$2" "$3")"
  _qa_running_at "$marker" "$4" || return 0
  c_ok "land: the QA recording of ${4:0:12} is running - waiting up to $((max / 60)) min for it"
  while _qa_running_at "$marker" "$4"; do
    if [ "$waited" -ge "$max" ]; then
      c_warn "land: the QA recording of ${4:0:12} is still running after $((max / 60)) min - landing without it"; return 0
    fi
    sleep 5; waited=$((waited + 5))
  done
  st="$(jq -r --arg h "$4" 'if .head == $h then .status else "none" end' "$(_qa_status_file "$1" "$2" "$3")" 2>/dev/null)" || st=none
  c_ok "land: the QA recording of ${4:0:12} finished after ${waited}s - ${st}"
}

# Nothing holds the box's recording lock (a test that takes it on its own shell is quiet about it).
_qa_free() { mkdir -p -- "$(dirname -- "$(_qa_lock_file)")" 2>/dev/null; ( exec 9>>"$(_qa_lock_file)" && flock -n 9 ) >/dev/null 2>&1; }

# The job, detached: the systemd user unit where there is a user manager (one name, so one at a time), else a session
# of its own. Its output goes to the PR's log. 1 when it could not start.
_qa_launch() { # <ws> <wsdir> <repo> <pr> <head>
  local ws="$1" wsdir="$2" repo="$3" pr="$4" head="$5" log bin k
  local -a envs=()
  mkdir -p -- "$(_qa_dir "$wsdir")" || return 1
  log="$(_qa_log_file "$wsdir" "$repo" "$pr")"
  bin="${CEL_QA_RECORD_BIN:-$CEL_ROOT/bin/cel}"
  printf '\n== %s: recording %s#%s at %s ==\n' "$(date -u +%FT%TZ)" "$repo" "$pr" "${head:0:12}" >> "$log"
  if ! cel_under_suite && have systemd-run && systemctl --user show-environment >/dev/null 2>&1; then
    systemctl --user is-active --quiet "$_QA_UNIT.service" 2>/dev/null && return 1
    for k in PATH HOME CEL_ROOT CEL_REGISTRY XDG_DATA_HOME XDG_STATE_HOME XDG_CONFIG_HOME XDG_CACHE_HOME XDG_RUNTIME_DIR; do
      [ -z "${!k:-}" ] || envs+=(--setenv="$k=${!k}")
    done
    systemd-run --user --quiet --collect --unit "$_QA_UNIT" "${envs[@]}" \
      -p StandardOutput="append:$log" -p StandardError="append:$log" \
      "$bin" qa record "$repo#$pr" --workspace "$ws" --head "$head" >/dev/null 2>&1
    return
  fi
  setsid "$bin" qa record "$repo#$pr" --workspace "$ws" --head "$head" >> "$log" 2>&1 </dev/null &
}

# THE STEWARD'S PASS (the qa_record step). Every open, ready PR of every workspace's repos is looked at once per head:
# one that changes no UI is marked checked; the first UI PR without a recording at its head gets one started, and
# nothing else starts while it runs. Never waits for a recording.
_qa_workspaces() { registry_names 2>/dev/null; }
_qa_wsdir()      { registry_path "$1" 2>/dev/null; }
qa_record_tick() {
  local ws wsdir repo pr head draft ui author checked
  for ws in $(_qa_workspaces); do
    wsdir="$(_qa_wsdir "$ws")" && [ -n "$wsdir" ] || continue
    for repo in $(ws_repo_names "$wsdir" 2>/dev/null); do
      while IFS=$'\t' read -r pr head draft author; do
        [ -n "$pr" ] && [[ "$head" =~ ^[0-9a-f]{40}$ ]] || continue
        [ "$draft" = false ] || continue
        _qa_checked_path "$wsdir" "$repo" "$pr"
        checked=""; IFS= read -r checked 2>/dev/null < "$_QA_CHECKED_PATH" || true
        [ "$checked" != "$head" ] || continue
        [ "$(jq -r '(.repo // "") + " " + (.head // "")' "$(_qa_status_file "$wsdir" "$repo" "$pr")" 2>/dev/null)" != "$repo $head" ] || continue
        # after the two local reads: on Forgejo this asks the forge who we are
        _preview_ours "$wsdir" "$repo" "$author" || continue
        _qa_free || return 0
        ui="$(_qa_ui_files "$wsdir" "$repo" "$pr")" || continue
        if [ -z "$ui" ]; then _qa_mark_checked "$wsdir" "$repo" "$pr" "$head"; continue; fi
        _qa_launch "$ws" "$wsdir" "$repo" "$pr" "$head" && c_ok "qa record: $repo#$pr at ${head:0:12} - recording started"
        return 0
      done < <(forge_pr_list "$wsdir" "$repo" open --limit 30 2>/dev/null | jq -r '.[] | "\(.number)\t\(.head_sha)\t\(.draft)\t\(.author // "")"' 2>/dev/null)
    done
  done
  return 0
}

# Builder photos never set the recorder's status, even when no preview exists.
# Their folder is per repo and their names include the full head, not a branch.
_qa_builder_shots() {
  local target="${1:-}" ws='' want='' repo pr wsdir product view head why=''
  local -a files=()
  [[ "$target" =~ ^([A-Za-z0-9_][A-Za-z0-9_.-]{0,120})#([1-9][0-9]{0,8})$ ]] || die 'cel qa shots: expected <repo>#<n> [--head sha] [--workspace W] (<images...> | --why "<one line>")'
  repo="${BASH_REMATCH[1]}"; pr="${BASH_REMATCH[2]}"; shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --workspace) [ -n "${2:-}" ] || die 'cel qa shots: missing workspace'; ws="$2"; shift 2 ;;
      --head) [[ "${2:-}" =~ ^[0-9a-f]{40}$ ]] || die 'cel qa shots: --head needs a full commit SHA'; want="$2"; shift 2 ;;
      --why) [ -n "${2:-}" ] || die 'cel qa shots: --why needs its one line'; why="$2"; shift 2 ;;
      --) shift; files+=("$@"); break ;;
      -*) die "cel qa shots: unknown option $1" ;;
      *) files+=("$1"); shift ;;
    esac
  done
  # THE LINE OR THE PICTURES, NEVER BOTH: a line says why there is nothing to see (a2); pictures show what changed
  if [ -n "$why" ] && [ "${#files[@]}" -gt 0 ]; then die 'cel qa shots: give pictures or --why, not both'; fi
  if [ -z "$why" ]; then (( ${#files[@]} >= 1 && ${#files[@]} <= 12 )) || die 'cel qa shots: give one to twelve screenshots'; fi
  wsdir="$(_forge_cli_ws "$ws")" || return 1
  if cel_agent_marked >/dev/null; then
    case "${CEL_ROLE:-}:${CEL_TEAM_ROLE:-}" in
      solo:|orchestrator:|member:builder) ;;
      *) die 'cel qa shots: only the owner or a builder can submit screenshots' ;;
    esac
    cel_launch_identity 'cel qa shots'
    [ -n "${CEL_INBOX_WS:-}" ] && [ "$wsdir" -ef "$(registry_path "$CEL_INBOX_WS")" ] || die 'cel qa shots: not your workspace'
    product="$(_forge_cli_agent_product)" && [ -n "$product" ] && [ "$product" = "$(ws_product_of_repo "$wsdir" "$repo")" ] || die 'cel qa shots: not your product'
  fi
  ws_repo_names "$wsdir" | grep -Fx -- "$repo" >/dev/null || die "cel qa shots: unknown repo $repo"
  view="$(forge_pr_view "$wsdir" "$repo" "$pr")" || die "cel qa shots: cannot read $target"
  head="$(jq -er 'select(.state == "open") | .head_sha' <<<"$view")" && [[ "$head" =~ ^[0-9a-f]{40}$ ]] || die "cel qa shots: no open head for $target"
  [ -z "$want" ] || [ "$head" = "$want" ] || die "cel qa shots: $target has moved to $head"
  if [ -n "$why" ]; then
    python3 "$CEL_ROOT/tools/qa-record/builder_shots.py" "$wsdir" "$repo" "$pr" "$head" --why "$why" || return 1
    c_ok "cel qa shots: the line for $target at $head is kept"
    return 0
  fi
  python3 "$CEL_ROOT/tools/qa-record/builder_shots.py" "$wsdir" "$repo" "$pr" "$head" "${files[@]}" || return 1
  c_ok "cel qa shots: ${#files[@]} builder screenshot(s) for $target at $head"
}

# `cel qa record <repo>#<n> [--workspace W] [--head <sha>]`: record one PR's head now, in the foreground. 0 recorded or
# nothing to record, 1 failed (said on the PR), 2 could not run.
cmd_qa() {
  local verb="${1:-}" target="" ws="" want="" wsdir repo pr
  case "$verb" in
    shots) shift; _qa_builder_shots "$@"; return ;;
    record) ;;
    *) die 'usage: cel qa record <repo>#<n> [--workspace W] [--head <full-40-char-sha>] | cel qa shots <repo>#<n> [--head <full-40-char-sha>] [--workspace W] (<images...> | --why "<one line>")' ;;
  esac
  shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --workspace) ws="${2:-}"; shift 2 ;;
      --head) want="${2:-}"; shift 2; [[ "$want" =~ ^[0-9a-f]{40}$ ]] || die "cel qa record: --head wants the full 40-character commit SHA" ;;
      -*) die "cel qa record: unknown option $1" ;;
      *) [ -z "$target" ] || die "cel qa record: one <repo>#<n> at a time"; target="$1"; shift ;;
    esac
  done
  [[ "$target" =~ ^([A-Za-z0-9_.-]+)#([0-9]+)$ ]] || die "usage: cel qa record <repo>#<n> [--workspace W] [--head <sha>]"
  repo="${BASH_REMATCH[1]}"; pr="${BASH_REMATCH[2]}"
  wsdir="$(_preview_wsdir "$ws")" || return 1
  qa_record_pr "$wsdir" "$repo" "$pr" "$want"
}
