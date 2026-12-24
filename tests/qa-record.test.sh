# shellcheck shell=bash
# cel qa record (lib/qa-record.sh): a UI PR's before and after shots and a short video, kept where the dashboard reads a
# PR's visuals, with the outcome said on the PR. Real git, a real headless Chrome and ffmpeg record a FIXTURE page served
# by python's http.server (no product). The forge's gh and the systemd units are stubs: the units run their command in a
# session of its own and stop by process group, so the previews are real servers.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/qa-record.sh"
source "$CEL_ROOT/tests/lib/forgejo-stub.sh"

# THE RECORDER'S TOOLS: headless Chrome, ffmpeg and ffprobe. 0 when all are here. Missing on a box, a skip (2) said
# plainly; missing under CI (CI=true), a failure (1): the shard that runs this file installs them (.github/workflows/ci.yml).
_qa_chrome_ok() { [ -n "$(node --input-type=module -e "import {findChrome} from '$CEL_ROOT/tools/qa-record/chrome.mjs'; process.stdout.write(findChrome())")" ]; }
_qa_recorder_ready() {
  local missing=""
  _qa_chrome_ok || missing="headless Chrome"
  command -v ffmpeg >/dev/null 2>&1 || missing="${missing:+$missing, }ffmpeg"
  command -v ffprobe >/dev/null 2>&1 || missing="${missing:+$missing, }ffprobe"
  [ -z "$missing" ] && return 0
  if [ "${CI:-}" = true ]; then echo "FAIL: $missing missing on CI - the shard that runs qa-record.test.sh must install it"; return 1; fi
  echo "SKIP: $missing missing on this box"; return 2
}

# The PR 7 folder: the dashboard reads every qa-<focus>.shots folder of a PR, and the repo keeps two repos' folders apart.
_qa_shots7() { printf '%s' "$T/ws/.cel/reviews/pr-7/qa-auto-widget.shots"; }
# THE PR 7 STATUS: host state (lib/checkpoint.sh _qa_status_file), where the risk checkpoint reads it, not the shots folder.
_qa_status7() { _qa_status_file "$T/ws" widget 7; }

# A workspace whose repo has a preview with the given pages (a YAML list, indented), or no preview block at all. The
# preview's setup writes a line to $T/setup-ran each time a preview starts - one per side, since the base and the head each have a checkout of their own; it runs through the box's build slot (CEL_PREVIEW_SETUP_IN_SLOT).
_qa_write_ws() { # [pages-yaml | none]
  local pages="${1:-"        - name: home
          path: /
          when: [index.html]
          default: true
        - name: other
          path: /other.html
          when: [other.txt]"}"
  if [ "$pages" = none ]; then
    printf 'name: alpha\nrepos:\n  - name: widget\n    url: git@github.com:acme/widget.git\n' > "$T/ws/workspace.yaml"
    return
  fi
  cat > "$T/ws/workspace.yaml" <<YAML
name: alpha
repos:
  - name: widget
    url: git@github.com:acme/widget.git
    preview:
      cmd: "python3 -m http.server {port} --bind {host}"
      url: "http://{host}:{port}"
      setup: "echo ran >> $T/setup-ran"
      pages:
$pages
YAML
}

# The forge's gh: PRs from $T/heads/<n> (their heads), files from $T/files/<n>, comments appended to $T/comments/<n>.
_qa_gh_stub() {
  local fx="$CEL_ROOT/tests/fixtures/forge/github/pr-view.json"
  cat > "$T/gh" <<SH
#!/usr/bin/env bash
T='$T'; FX='$fx'
view() { jq -c --argjson n "\$1" --arg h "\$(cat "\$T/heads/\$1")" --arg a "\$(cat "\$T/author" 2>/dev/null || echo geoff)" '.number = \$n | .headRefOid = \$h | .state = "OPEN" | .isDraft = false | .author = {login: \$a}' "\$FX"; }
case "\$1 \$2" in
  "pr view") view "\$3" ;;
  "api user") echo geoff ;;
  "pr list") for n in \$(ls "\$T/heads"); do view "\$n"; done | jq -s '.' ;;
  "pr comment")
    n="\$3"; shift 3; body=""
    while [ \$# -gt 0 ]; do case "\$1" in --body) body="\$2"; shift 2 ;; *) shift ;; esac; done
    mkdir -p "\$T/comments"; printf '%s\n' "\$body" >> "\$T/comments/\$n"
    echo "https://github.com/acme/widget/pull/\$n#issuecomment-1" ;;
  "api repos/acme/widget/pulls/"*)
    n="\$(sed -E 's#.*/pulls/([0-9]+)/files.*#\1#' <<<"\$2")"; cat "\$T/files/\$n" ;;
  *) echo "unstubbed gh: \$*" >&2; exit 1 ;;
esac
SH
  chmod +x "$T/gh"
}

# Units: a unit's command runs under setsid, its pid in $T/units; stop kills its whole process group.
_qa_unit_stubs() {
  cat > "$T/systemd-run" <<SH
#!/usr/bin/env bash
unit=""; sep=0; cmd=()
for a in "\$@"; do
  if [ "\$sep" = 1 ]; then cmd+=("\$a"); continue; fi
  case "\$a" in
    --unit=*) unit="\${a#--unit=}" ;;
    --property=WorkingDirectory=*) ;;
    --) sep=1 ;;
  esac
done
mkdir -p "$T/units"
# setsid is the backgrounded command itself, so its pid is the session and process group the stop signals; the run
# script cds into its own worktree, so the unit's WorkingDirectory is not needed here.
setsid "\${cmd[@]}" > "$T/units/\$unit.log" 2>&1 < /dev/null &
echo \$! > "$T/units/\$unit.pid"
SH
  cat > "$T/systemctl" <<SH
#!/usr/bin/env bash
args=("\$@"); [ "\${args[0]}" = --user ] && args=("\${args[@]:1}")
verb="\${args[0]}"; unit="\${args[\${#args[@]}-1]}"; unit="\${unit%.service}"
pidf="$T/units/\$unit.pid"
case "\$verb" in
  is-active) [ -f "\$pidf" ] && kill -0 "\$(cat "\$pidf")" 2>/dev/null ;;
  stop)
    if [ -f "\$pidf" ]; then p="\$(cat "\$pidf")"; kill -TERM -- -"\$p" 2>/dev/null; sleep 1; kill -KILL -- -"\$p" 2>/dev/null; fi
    rm -f "\$pidf"; exit 0 ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$T/systemd-run" "$T/systemctl"
}

_qa_setup() {
  T="$(mktemp -d)"
  local o="$T/origin.git" base
  git init -q --bare "$o"; git --git-dir="$o" symbolic-ref HEAD refs/heads/main
  git init -q "$T/seed"; git -C "$T/seed" config user.email t@t; git -C "$T/seed" config user.name t
  printf '<!doctype html><title>fixture</title><h1>before heading</h1><p>before text</p>\n' > "$T/seed/index.html"
  printf 'echo lib\n' > "$T/seed/x.sh"
  printf 'other before\n' > "$T/seed/other.txt"
  git -C "$T/seed" add -A; git -C "$T/seed" commit -q -m base
  git -C "$T/seed" push -q "$o" HEAD:refs/heads/main
  base="$(git -C "$T/seed" rev-parse HEAD)"
  # PR 7 changes the page (a UI file); PR 8 changes a shell script only
  git -C "$T/seed" checkout -q -b ui-change
  printf '<!doctype html><title>fixture</title><h1>after heading</h1><p>after text</p>\n' > "$T/seed/index.html"
  git -C "$T/seed" commit -q -am "change the page"
  QA_HEAD="$(git -C "$T/seed" rev-parse HEAD)"
  git -C "$T/seed" push -q "$o" HEAD:refs/pull/7/head
  git -C "$T/seed" checkout -q -b tool-change "$base"
  printf 'echo lib two\n' > "$T/seed/x.sh"
  git -C "$T/seed" commit -q -am "change the script"
  QA_HEAD8="$(git -C "$T/seed" rev-parse HEAD)"
  git -C "$T/seed" push -q "$o" HEAD:refs/pull/8/head
  mkdir -p "$T/ws/repos" "$T/heads" "$T/files" "$T/comments"
  git clone -q "$o" "$T/ws/repos/widget"
  printf '%s' "$QA_HEAD" > "$T/heads/7"; printf '%s' "$QA_HEAD8" > "$T/heads/8"
  printf '[[{"filename":"index.html"}]]' > "$T/files/7"
  printf '[[{"filename":"x.sh"}]]' > "$T/files/8"
  _qa_write_ws
  _qa_gh_stub; _qa_unit_stubs
  export CEL_FORGE_GH="$T/gh" CEL_SERVE_STATE="$T/state" CEL_SERVE_SYSTEMD_RUN="$T/systemd-run" \
    CEL_SERVE_SYSTEMCTL="$T/systemctl" CEL_PREVIEW_HOST=127.0.0.1 CEL_PREVIEW_PORT_BASE=47300 \
    CEL_PREVIEW_WAIT=20 XDG_STATE_HOME="$T/state-home"
}

_qa_down() {
  local f p
  for f in "$T"/units/*.pid; do
    [ -f "$f" ] || continue
    p="$(cat "$f")"; kill -KILL -- -"$p" 2>/dev/null || true
  done
  unset CEL_FORGE_GH CEL_SERVE_STATE CEL_SERVE_SYSTEMD_RUN CEL_SERVE_SYSTEMCTL CEL_PREVIEW_HOST CEL_PREVIEW_PORT_BASE CEL_PREVIEW_WAIT XDG_STATE_HOME
  rm -rf "$T"
}

_qa_video_ok() { # <file> -> 0 when ffprobe reads it as at least a second long
  local d
  d="$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$1" 2>/dev/null)" || return 1
  awk -v d="$d" 'BEGIN { exit !(d + 0 >= 1) }'
}

test_qa_record_waits_for_dashboard_data_or_reports_timeout() {
  node --test "$CEL_ROOT/tests/qa-record-loaded.test.mjs"
}

_shots_setup() {
  _qa_setup
  trap _qa_down EXIT
  _qa_write_ws none
  printf 'products:\n  - {name: shop, repos: [widget]}\n' >> "$T/ws/workspace.yaml"
  export CEL_REGISTRY="$T/registry.yaml"
  printf 'workspaces:\n  alpha: {path: "%s"}\n' "$T/ws" > "$CEL_REGISTRY"
  source "$CEL_ROOT/tests/lib/launch-mirror.sh"
  launch_mirror_at "$T/proc"
  launch_mirror_wrap cmd_qa
  printf '%s' iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII= | base64 -d > "$T/screen.png"
  dest="$T/ws/.cel/reviews/pr-7/qa-builder-widget.shots"
  cd "$T/ws" || return 1
}

_shots_refused() {
  local msg
  if msg="$(cmd_qa shots "$@" 2>&1)"; then echo "unexpectedly accepted $*: $msg"; return 1; fi
  assert_contains "$msg" 'cel qa shots:'
}

test_builder_shots_refuse_another_product_workspace_or_role() {
  _shots_setup
  export CEL_ROLE=solo CEL_PRODUCT=shop CEL_INBOX_WS=alpha CEL_INBOX_ME=shop-dash
  CEL_PRODUCT=other _shots_refused widget#7 "$T/screen.png" || return 1
  CEL_INBOX_WS=beta _shots_refused widget#7 "$T/screen.png" || return 1
  CEL_ROLE=reviewer _shots_refused widget#7 "$T/screen.png" || return 1
  CEL_ROLE=member CEL_TEAM_ROLE=qa _shots_refused widget#7 "$T/screen.png" || return 1
  _shots_refused unknown#7 "$T/screen.png" || return 1
  _shots_refused widget#7 --head "$QA_HEAD8" "$T/screen.png" || return 1
  # Neither an edited product nor dropping the role can turn a reviewer into a builder/owner.
  CEL_ROLE=reviewer _launch_mirror_write
  if ( _launch_unmirrored_cmd_qa shots widget#7 "$T/screen.png" ); then return 1; fi
  if ( unset CEL_ROLE; _launch_unmirrored_cmd_qa shots widget#7 "$T/screen.png" ); then return 1; fi
  [ ! -e "$dest" ] || return 1
  (cmd_qa shots widget#7 --head "$QA_HEAD" "$T/screen.png") || return 1
  (CEL_ROLE=member CEL_TEAM_ROLE=builder CEL_TEAM=login CEL_TEAM_MEMBER=shop-login-builder CEL_INBOX_ME=shop-login-builder cmd_qa shots widget#7 "$T/screen.png") || return 1
  cmp "$dest/01-$QA_HEAD.png" "$T/screen.png"
}

test_builder_shots_reject_links_in_the_destination_and_a_missing_pr() {
  _shots_setup
  _shots_refused widget#99 "$T/screen.png" || return 1
  mkdir -p "$T/ws/.cel/reviews" "$T/elsewhere"
  ln -s "$T/elsewhere" "$T/ws/.cel/reviews/pr-7"
  _shots_refused widget#7 "$T/screen.png" || return 1
  [ ! -e "$T/elsewhere/qa-builder-widget.shots" ]
}

test_builder_shots_bind_the_open_head_and_never_count_as_a_recording() {
  _shots_setup
  "$CEL_ROOT/bin/cel" qa shots widget#7 "$T/screen.png" "$T/screen.png" || return 1
  cmp "$dest/02-$QA_HEAD.png" "$T/screen.png" || return 1
  printf 'not a screenshot' > "$T/fake.png"
  ln -s "$T/screen.png" "$T/link.png"
  _shots_refused widget#7 "$T/screen.png" "$T/fake.png" || return 1
  _shots_refused widget#7 "$T/link.png" || return 1
  cmp "$dest/02-$QA_HEAD.png" "$T/screen.png" || return 1
  printf '%s' "$QA_HEAD8" > "$T/heads/7"
  (cmd_qa shots widget#7 "$T/screen.png") || return 1
  cmp "$dest/01-$QA_HEAD8.png" "$T/screen.png" || return 1
  [ ! -e "$dest/02-$QA_HEAD.png" ] && [ ! -e "$(_qa_status7)" ] && [ ! -e "$(_qa_shots7)" ]
}

test_a_ui_pr_gets_before_after_shots_and_a_video_kept_for_the_dashboard() {
  _qa_recorder_ready || { [ $? -eq 2 ] && return 0; return 1; }
  _qa_setup
  local out rc=0 shots h12 r
  out="$(qa_record_pr "$T/ws" widget 7 "$QA_HEAD" 2>&1)" || rc=$?
  shots="$(_qa_shots7)"; h12="${QA_HEAD:0:12}"
  [ "$rc" -eq 0 ] || { printf '%s\n' "$out"; tail -n 20 "$T/ws/.cel/qa-record/widget-pr-7.log" 2>/dev/null; _qa_down; return 1; }
  for r in "home-before-$h12.png" "home-after-$h12.png" "home-$h12.webm"; do
    [ -s "$shots/$r" ] || { echo "missing $r in $shots: $(ls "$shots" 2>&1 | tr '\n' ' ')"; _qa_down; return 1; }
  done
  if cmp -s "$shots/home-before-$h12.png" "$shots/home-after-$h12.png"; then echo "the before and after shots are the same picture"; _qa_down; return 1; fi
  _qa_video_ok "$shots/home-$h12.webm" || { echo "the video is shorter than a second"; _qa_down; return 1; }
  assert_eq "$(jq -r .status "$(_qa_status7)")" ok || { _qa_down; return 1; }
  assert_eq "$(jq -r .head "$(_qa_status7)")" "$QA_HEAD" || { _qa_down; return 1; }
  assert_eq "$(jq -r '[.pages[].name] | join(",")' "$(_qa_status7)")" home || { _qa_down; return 1; }
  assert_contains "$(cat "$T/comments/7")" "QA recording at $h12 (cel): 1 page(s)" || { _qa_down; return 1; }
  # each side's preview ran its setup once, in its own checkout, through the box's build slot: the base and the head
  assert_eq "$(cat "$T/setup-ran" 2>/dev/null)" "$(printf 'ran\nran')" || { echo "the preview setup did not run once per side: $(tr '\n' ' ' < "$T/setup-ran" 2>/dev/null)"; _qa_down; return 1; }
  [ -d "$HOME/.local/share/cel/build-slot" ] || { echo "the setup did not go through the build slot"; _qa_down; return 1; }
  # both previews stopped and removed: no record and no worktree left behind
  [ -z "$(ls "$CEL_SERVE_STATE"/*.json "$CEL_SERVE_STATE"/previews/*.json 2>/dev/null)" ] || { echo "a preview record is left: $(ls "$CEL_SERVE_STATE" "$CEL_SERVE_STATE/previews" 2>/dev/null | tr '\n' ' ')"; _qa_down; return 1; }
  [ -z "$(ls -A "$T/ws/.cel/previews" 2>/dev/null)" ] || { echo "a preview checkout is left"; _qa_down; return 1; }
  _qa_down
}

# SCREENS BEHIND A SIGN-IN (preview.signin). The app is tests/lib/qa-signin-app.py: it knows one password, the one its
# preview was given, and notes what it saw in $T/notes. 127.0.0.2 stands in for the box's address on the network.
_qa_write_signin_ws() { # <address the app listens on> [pages path]
  mkdir -p "$T/notes"
  cat > "$T/ws/workspace.yaml" <<YAML
name: alpha
repos:
  - name: widget
    url: git@github.com:acme/widget.git
    preview:
      cmd: "exec python3 $CEL_ROOT/tests/lib/qa-signin-app.py $1 {port} $T/notes"
      url: "http://{host}:{port}"
      setup: "env | grep -c CEL_SIGNIN >> $T/notes/setup-saw || true"
      pages: [{ name: home, path: "${2:-/}" }]
      signin:
        env: { APP_PASSWORD: "{secret}" }
        seed: "printf '%s' \"\$CEL_SIGNIN_USER\" > $T/notes/seeded"
        path: /login
        steps:
          - { fill: "#who", with: "{user}" }
          - { fill: "#password", with: "{secret}" }
          - { click: "button[type=submit]" }
        done: "nav.account"
YAML
  export CEL_PREVIEW_HOST=127.0.0.2
}

test_a_recording_signs_in_with_a_login_of_its_own_and_films_the_signed_in_page() {
  _qa_recorder_ready || { [ $? -eq 2 ] && return 0; return 1; }
  _qa_setup; _qa_write_signin_ws "{host}"
  local out rc=0 h12="${QA_HEAD:0:12}" shots secret hit f
  out="$(CEL_QA_SECONDS=1 qa_record_pr "$T/ws" widget 7 "$QA_HEAD" 2>&1)" || rc=$?
  shots="$(_qa_shots7)"
  [ "$rc" -eq 0 ] || { printf '%s\n' "$out"; cat "$T"/units/*.log 2>/dev/null; _qa_down; return 1; }
  for f in "home-before-$h12.png" "home-after-$h12.png" "home-$h12.webm"; do
    [ -s "$shots/$f" ] || { echo "missing $f"; _qa_down; return 1; }
  done
  # the page was served to a signed-in browser on both sides, after one sign-in each with the same password
  assert_eq "$(sort "$T/notes/secrets" | uniq -c | awk '{print $1}')" 2 || { _qa_down; return 1; }
  [ "$(grep -cx / "$T/notes/seen")" -ge 4 ] || { echo "the page was not opened after each sign-in: $(cat "$T/notes/seen")"; _qa_down; return 1; }
  secret="$(head -n 1 "$T/notes/secrets")"
  assert_eq "$(cat "$T/notes/seeded")" "recorder@example.invalid" || { _qa_down; return 1; }
  assert_contains "$(cat "$T/comments/7")" "signed in with a test login made for this recording" || { _qa_down; return 1; }
  # no other device reaches it: the address on the network refused while both previews were signed in to
  assert_eq "$(sort -u "$T/notes/other-device")" refused || { _qa_down; return 1; }
  # its HOME is its own and was empty, and the install step never had the login
  assert_eq "$(grep -vc '/\.cel/previews/preview-widget-pr7-rec-[a-z]*\.state/home: 0$' "$T/notes/home")" 0 || { cat "$T/notes/home"; _qa_down; return 1; }
  assert_eq "$(sort -u "$T/notes/setup-saw")" 0 || { _qa_down; return 1; }
  # the password is on no command line, and in no log, status, comment, picture or other file; the app's own line is masked
  if grep -qF -- "$secret" "$T/notes/ps"; then echo "the test login is on a command line"; _qa_down; return 1; fi
  rm -f "$T/notes/secrets" "$T/notes/ps"
  hit="$(grep -rlaF -- "$secret" "$T" "$HOME" 2>/dev/null || true)"; [ -z "$hit" ] || { echo "the test login is in: $hit"; _qa_down; return 1; }
  if grep -qF -- "$secret" <<<"$out"; then echo "the test login is in the recording's output"; _qa_down; return 1; fi
  assert_contains "$(cat "$T"/units/*.log)" "signed in recorder@example.invalid with ***" || { _qa_down; return 1; }
  [ -z "$(ls -A "$T/ws/.cel/previews" 2>/dev/null)" ] || { echo "a preview is left"; _qa_down; return 1; }
  [ "$(_qa_secret)" != "$(_qa_secret)" ] || { echo "two recordings would share a login"; _qa_down; return 1; }
  _qa_down
}

# An app that ignores {host} is open to the network while it is filmed: another device gets the form, and no way in.
test_another_device_can_open_a_signed_in_preview_that_listens_wide_but_not_sign_in_to_it() {
  _qa_recorder_ready || { [ $? -eq 2 ] && return 0; return 1; }
  _qa_setup; _qa_write_signin_ws 0.0.0.0
  local rc=0
  CEL_QA_SECONDS=1 qa_record_pr "$T/ws" widget 7 "$QA_HEAD" >"$T/out" 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || { cat "$T/out" "$T"/units/*.log; _qa_down; return 1; }
  assert_eq "$(sort "$T/notes/other-device" | uniq -c | sed 's/^ *//')" "2 /login, 401" || { _qa_down; return 1; }
  _qa_down
}

# The recorder alone against the app, a case each: what it says, and that it says it without the login. The app answers on
# 127.0.0.2 and accounts.localhost too, and for any host as the proxy the environment names, so those three cases fail only
# because the browser may not go there. The suite's own all_proxy is dropped: Chrome would take it over the app.
test_a_sign_in_that_does_not_hold_or_a_page_showing_the_login_is_not_filmed() {
  _qa_recorder_ready || { [ $? -eq 2 ] && return 0; return 1; }
  T="$(mktemp -d)"; mkdir -p "$T/notes" "$T/shots"
  local app secret path login steps want out rc fail=0 port=47390
  secret="$(_qa_secret)"
  APP_PASSWORD="$secret" python3 "$CEL_ROOT/tests/lib/qa-signin-app.py" 0.0.0.0 "$port" "$T/notes" >/dev/null 2>&1 & app=$!
  _qa_wait_up "http://127.0.0.1:$port" 20 || { echo "the app did not start"; kill "$app"; rm -rf "$T"; return 1; }
  local fill='{"fill": "#password", "with": "{secret}"}' click='{"click": "button"}'
  while IFS='|' read -r path login steps want; do
    jq -n --arg shots "$T/shots" --arg o "http://127.0.0.1:$port" --arg path "$path" --arg login "$login" --argjson steps "$steps" \
      '{shots: $shots, tag: "0123456789ab", seconds: 1, pages: [{name: "home", before: null, after: ($o + $path)}],
        signin: {before: ($o + $login), after: ($o + $login), steps: $steps, done: "nav.account"}}' > "$T/cfg"
    rc=0; out="$(env -u all_proxy -u ALL_PROXY http_proxy="http://127.0.0.1:$port" CEL_QA_STEP_MS=1500 CEL_SIGNIN_SECRET="$secret" node "$CEL_ROOT/tools/qa-record/record.mjs" "$T/cfg" 2>/dev/null)" || rc=$?
    [ "$rc" -eq 1 ] || { echo "$path from $login: exited $rc, not 1: $out"; fail=1; }
    case "$(jq -r '.stage + ": " + .why' <<<"$out")" in *"$want"*) ;; *) echo "$path from $login: wanted '$want', got $out"; fail=1 ;; esac
    if grep -qF -- "$secret" <<<"$out"; then echo "$path from $login: the login is in the reason"; fail=1; fi
    [ -z "$(ls -A "$T/shots")" ] || { echo "$path from $login: a picture was taken"; fail=1; }
  done <<CASES
/secret|/login|[$fill, $click]|signin: the after page home shows the test login's secret
/secret-upper|/login|[$fill, $click]|signin: the after page home shows the test login's secret
/secret-shadow|/login|[$fill, $click]|signin: the after page home shows the test login's secret
/secret-bare|/login|[$fill, $click]|signin: the after page home shows the test login's secret
/secret-frame|/login|[$fill, $click]|signin: the after page home shows the test login's secret
/|/away?accounts.example.invalid|[{"click": "#sso"}, $fill, $click]|signin: the after sign-in stopped at step 2: nothing to use matches #password (the page went to accounts.example.invalid:$port; a signed-in recording reaches this machine only)
/once|/login|[$fill, $click]|signin: the after page home shows the sign-in form
/|/away?127.0.0.2|[{"click": "#sso"}, $fill, $click]|signin: the after sign-in stopped at step 2: nothing to use matches #password (the page went to 127.0.0.2:$port; a signed-in recording reaches this machine only)
/|/away?accounts.localhost|[{"click": "#sso"}, $fill, $click]|signin: the after sign-in stopped at step 2: nothing to use matches #password (the page went to accounts.localhost:$port; a signed-in recording reaches this machine only)
/|/login|[$fill, {"click": "a[["}]|signin: "a[[" is not a CSS selector
CASES
  kill "$app" 2>/dev/null; rm -rf "$T"
  return "$fail"
}

test_the_mask_takes_the_login_out_of_a_previews_output_even_when_it_comes_in_two_parts() {
  local out
  out="$({ printf 'a Rec-01 b Rec-0'; sleep 0.3; printf '123 c\nd Rec-0'; } | CEL_SIGNIN_SECRET=Rec-0123 node "$CEL_ROOT/tools/preview/mask.mjs")"
  assert_eq "$out" "$(printf 'a Rec-01 b *** c\nd Rec-0')"
}

test_a_failed_recording_says_so_on_the_pr_with_why() {
  _qa_recorder_ready || { [ $? -eq 2 ] && return 0; return 1; }
  _qa_setup
  _qa_write_ws "        - name: home
          path: /missing.html
          default: true"
  local rc=0 shots h12
  qa_record_pr "$T/ws" widget 7 "$QA_HEAD" >"$T/out" 2>&1 || rc=$?
  shots="$(_qa_shots7)"; h12="${QA_HEAD:0:12}"
  [ "$rc" -eq 1 ] || { echo "a failed recording exited $rc, not 1"; cat "$T/out"; _qa_down; return 1; }
  assert_eq "$(jq -r .status "$(_qa_status7)")" failed || { _qa_down; return 1; }
  assert_contains "$(jq -r .why "$(_qa_status7)")" "answered HTTP 404" || { _qa_down; return 1; }
  assert_eq "$(jq -r .commented "$(_qa_status7)")" true || { _qa_down; return 1; }
  assert_contains "$(cat "$T/comments/7")" "QA recording at $h12 failed: the before page home answered HTTP 404" || { _qa_down; return 1; }
  [ -z "$(ls -A "$shots" 2>/dev/null)" ] || { echo "a failed head keeps visuals"; _qa_down; return 1; }
  _qa_down
}

test_a_ui_pr_in_a_repo_with_no_preview_says_so_on_the_pr() {
  _qa_setup
  _qa_write_ws none
  local rc=0
  qa_record_pr "$T/ws" widget 7 "$QA_HEAD" >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 1 || { _qa_down; return 1; }
  assert_contains "$(jq -r .why "$(_qa_status7)")" "no preview declared for widget" || { _qa_down; return 1; }
  assert_contains "$(cat "$T/comments/7")" "QA recording at ${QA_HEAD:0:12} failed: no preview declared for widget" || { echo "$(cat "$T/comments/7")"; _qa_down; return 1; }
  _qa_down
}

test_a_pr_that_changes_no_ui_records_nothing() {
  _qa_setup
  local rc=0
  qa_record_pr "$T/ws" widget 8 "$QA_HEAD8" >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 0 || { _qa_down; return 1; }
  [ ! -e "$T/ws/.cel/reviews/pr-8" ] || { echo "a PR with no UI got a shots folder"; _qa_down; return 1; }
  [ ! -s "$T/comments/8" ] || { echo "a PR with no UI was commented on"; _qa_down; return 1; }
  assert_eq "$(cat "$T/ws/.cel/qa-record/widget-pr-8.checked")" "$QA_HEAD8" || { _qa_down; return 1; }
  _qa_down
}

test_a_new_head_replaces_the_visuals_of_the_head_before() {
  _qa_recorder_ready || { [ $? -eq 2 ] && return 0; return 1; }
  _qa_setup
  local shots old new rc=0 head2
  shots="$(_qa_shots7)"
  qa_record_pr "$T/ws" widget 7 "$QA_HEAD" >/dev/null 2>&1 || { echo "the first head did not record"; _qa_down; return 1; }
  old="${QA_HEAD:0:12}"
  git -C "$T/seed" checkout -q ui-change
  printf '<!doctype html><title>fixture</title><h1>third heading</h1><p>third text</p>\n' > "$T/seed/index.html"
  git -C "$T/seed" commit -q -am "change the page again"
  head2="$(git -C "$T/seed" rev-parse HEAD)"
  git -C "$T/seed" push -q "$T/origin.git" HEAD:refs/pull/7/head
  printf '%s' "$head2" > "$T/heads/7"
  qa_record_pr "$T/ws" widget 7 "$head2" >/dev/null 2>&1 || rc=$?
  new="${head2:0:12}"
  assert_eq "$rc" 0 || { _qa_down; return 1; }
  [ ! -e "$shots/home-after-$old.png" ] && [ ! -e "$shots/home-$old.webm" ] || { echo "the first head's visuals are still in the folder"; _qa_down; return 1; }
  [ -s "$shots/home-after-$new.png" ] && [ -s "$shots/home-$new.webm" ] || { echo "the new head's visuals are missing"; _qa_down; return 1; }
  assert_eq "$(jq -r .head "$(_qa_status7)")" "$head2" || { _qa_down; return 1; }
  _qa_down
}

# THE PAGES A RECORDING SHOOTS (tools/qa-record/pages.py): the pages of the changed screens, else the defaults, at most
# four; a page with no when and no default is a default too.
test_the_pages_of_a_pr_are_its_changed_screens_else_the_defaults_at_most_four() {
  local pages out
  pages='[{"name":"home","path":"/","when":["app/Home.tsx"],"default":true},{"name":"risk","path":"/risk","when":["app/Risk.tsx"],"default":true},{"name":"inbox","path":"/inbox","default":true},{"name":"backlog","path":"/backlog","when":["app/Backlog.tsx"]},{"name":"talk","path":"/talk","when":["app/Talk.tsx"]},{"name":"hosts","path":"/hosts"},{"name":"skills","path":"/skills","when":["app/Skills.tsx"]}]'
  out="$(printf '%s' "$pages" | python3 "$CEL_ROOT/tools/qa-record/pages.py" <(printf 'app/Risk.tsx\n'))" || return 1
  assert_eq "$(jq -c '[.[].name]' <<<"$out")" '["risk"]' || return 1
  out="$(printf '%s' "$pages" | python3 "$CEL_ROOT/tools/qa-record/pages.py" <(printf 'app/styles.css\n'))" || return 1
  assert_eq "$(jq -c '[.[].name]' <<<"$out")" '["home","risk","inbox","hosts"]' || return 1
  out="$(printf '%s' "$pages" | python3 "$CEL_ROOT/tools/qa-record/pages.py" <(printf 'app/Talk.tsx\napp/Skills.tsx\napp/Backlog.tsx\napp/Risk.tsx\napp/Talk2.tsx\n'))" || return 1
  assert_eq "$(jq -c '[.[].name]' <<<"$out")" '["risk","backlog","talk","skills"]' || return 1
}

# THE LAND WAIT (lib/qa-record.sh qa_wait_for_recording): a recording of this head that is running is waited for, bounded
# and said; nothing running, nothing said.
test_land_waits_for_a_running_recording_of_its_head_and_says_so() {
  _qa_setup
  local marker out rc=0 head="$QA_HEAD"
  marker="$(_qa_running_file "$T/ws" widget 7)"
  mkdir -p "$(dirname "$marker")"
  printf '%s %s\n' "$head" "$$" > "$marker"
  out="$(CEL_QA_LAND_WAIT_SECS=1 qa_wait_for_recording "$T/ws" widget 7 "$head")" || rc=$?
  assert_eq "$rc" 0 || { _qa_down; return 1; }
  assert_contains "$out" "the QA recording of ${head:0:12} is running - waiting up to 0 min for it" || { echo "$out"; _qa_down; return 1; }
  assert_contains "$out" "still running after 0 min - landing without it" || { echo "$out"; _qa_down; return 1; }
  # the marker names another head, or its process is gone: nothing to wait for
  printf '%s %s\n' "${QA_HEAD8}" "$$" > "$marker"
  out="$(qa_wait_for_recording "$T/ws" widget 7 "$head")"; [ -z "$out" ] || { echo "a recording of another head was waited for: $out"; _qa_down; return 1; }
  printf '%s %s\n' "$head" 999999 > "$marker"
  out="$(qa_wait_for_recording "$T/ws" widget 7 "$head")"; [ -z "$out" ] || { echo "a dead recording was waited for: $out"; _qa_down; return 1; }
  rm -f -- "$marker"
  out="$(qa_wait_for_recording "$T/ws" widget 7 "$head")"; [ -z "$out" ] || { echo "a PR with no recording running said something: $out"; _qa_down; return 1; }
  _qa_down
}

test_the_steward_tick_starts_one_recording_for_a_ui_head_and_checks_the_rest() {
  _qa_setup
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/launched"\n' "$T" > "$T/record-bin"
  chmod +x "$T/record-bin"
  _qa_workspaces() { printf 'alpha\n'; }
  _qa_wsdir() { printf '%s\n' "$T/ws"; }
  CEL_QA_RECORD_BIN="$T/record-bin" qa_record_tick
  local i
  for i in $(seq 1 50); do [ -s "$T/launched" ] && break; sleep 0.2; done
  assert_eq "$(cat "$T/launched" 2>/dev/null)" "qa record widget#7 --workspace alpha --head $QA_HEAD" || { _qa_down; return 1; }
  # with PR 7 recorded at its head, the next tick launches nothing and marks the UI-free PR 8 checked
  mkdir -p "$(dirname -- "$(_qa_status7)")"
  printf '{"repo":"widget","pr":7,"head":"%s","status":"ok"}' "$QA_HEAD" > "$(_qa_status7)"
  rm -f "$T/launched"
  CEL_QA_RECORD_BIN="$T/record-bin" qa_record_tick
  sleep 1
  [ ! -s "$T/launched" ] || { echo "a second tick launched: $(cat "$T/launched")"; _qa_down; return 1; }
  assert_eq "$(cat "$T/ws/.cel/qa-record/widget-pr-8.checked" 2>/dev/null)" "$QA_HEAD8" || { _qa_down; return 1; }
  _qa_down
}

# A RECORDER KILLED MID-CAPTURE LEAVES NOTHING BEHIND: no Chrome still running on its profile, no profile or scratch folder
# left, and the box's recording lock free. A Chrome that kept the lock's descriptor would hold the lock for every later PR;
# lib/qa-record.sh's _qa_capture closes the descriptor for the recorder, and tools/qa-record/record.mjs stops Chrome and
# removes its folders on TERM. The runner sets -e, so each command that may fail says so (|| true, or a test in if): a
# failed check is then named, never a silent end of the test.
_qa_killed_down() { # <folder> <server pid>: this test's own server, Chrome and folder, whatever the checks said
  [ -z "$2" ] || kill "$2" 2>/dev/null || true
  pkill -KILL -f -- "$1/tmp/" 2>/dev/null || true
  rm -rf -- "$1"
}
# ---- Forgejo: gizmo's PR 7 through the forge stub (tests/lib/forgejo-stub.sh) ----
# The same two heads as the GitHub tests, in a clone named gizmo, on the stub's geoff/gizmo over plain http. gh is a
# stub that logs and fails: a Forgejo PR that reaches GitHub is named in the log.
_qa_fj_setup() {
  _qa_setup
  mv "$T/ws/repos/widget" "$T/ws/repos/gizmo"
  cat > "$T/ws/workspace.yaml" <<YAML
name: alpha
repos:
  - name: gizmo
    url: git@forgejo-ct.internal:geoff/gizmo.git
    forge: forgejo
    host: http://forgejo.internal
    preview:
      cmd: "python3 -m http.server {port} --bind {host}"
      url: "http://{host}:{port}"
      setup: "echo ran >> $T/setup-ran"
      pages:
        - name: home
          path: /
          when: [index.html]
          default: true
YAML
  _forgejo_stub "$T/fj"
  printf '#!/usr/bin/env bash\necho "gh was called: $*" >> "%s/gh.log"\nexit 9\n' "$T" > "$T/no-gh"
  chmod +x "$T/no-gh"
  export CEL_FORGE_GH="$T/no-gh" STUB_FJ_HEAD="$QA_HEAD" \
    STUB_FJ_FILES='[{"filename":"index.html","previous_filename":"","status":"modified"}]'
}
_qa_fj_down() {
  unset STUB_FJ_HEAD STUB_FJ_FILES STUB_FJ_LOGIN CEL_FORGE_CURL CEL_TESTING FJ_TOKEN
  _qa_down
}

test_a_forgejo_ui_pr_is_recorded_at_its_exact_head_and_its_token_stays_out_of_argv_logs_and_env() {
  _qa_recorder_ready || { [ $? -eq 2 ] && return 0; return 1; }
  _qa_fj_setup
  local out rc=0 shots h12 r hit
  out="$(qa_record_pr "$T/ws" gizmo 7 "$QA_HEAD" 2>&1)" || rc=$?
  shots="$T/ws/.cel/reviews/pr-7/qa-auto-gizmo.shots"; h12="${QA_HEAD:0:12}"
  [ "$rc" -eq 0 ] || { printf '%s\n' "$out"; tail -n 20 "$T/ws/.cel/qa-record/gizmo-pr-7.log" 2>/dev/null; _qa_fj_down; return 1; }
  for r in "home-before-$h12.png" "home-after-$h12.png" "home-$h12.webm"; do
    [ -s "$shots/$r" ] || { echo "missing $r in $shots: $(ls "$shots" 2>&1 | tr '\n' ' ')"; _qa_fj_down; return 1; }
  done
  _qa_video_ok "$shots/home-$h12.webm" || { echo "the video is shorter than a second"; _qa_fj_down; return 1; }
  assert_eq "$(jq -r .status "$(_qa_status_file "$T/ws" gizmo 7)")" ok || { _qa_fj_down; return 1; }
  assert_eq "$(jq -r .head "$(_qa_status_file "$T/ws" gizmo 7)")" "$QA_HEAD" || { _qa_fj_down; return 1; }
  assert_contains "$(cat "$FJ_LOG")" "POST http://forgejo.internal/api/v1/repos/geoff/gizmo/issues/7/comments" || { _qa_fj_down; return 1; }
  [ ! -s "$T/gh.log" ] || { echo "a Forgejo PR reached gh: $(cat "$T/gh.log")"; _qa_fj_down; return 1; }
  # THE TOKEN: in no argv, no log, no status and no unit's output. It went to curl on stdin, and only there.
  printf '%s\n' "$out" > "$T/out.txt"
  hit="$(grep -rlF -- "$FJ_TOKEN" "$FJ_ARGV_LOG" "$T/out.txt" "$T/ws/.cel/qa-record" "$T/ws/.cel/reviews" "$T/units" "$T/state" "$T/state-home" "$T/setup-ran" 2>/dev/null || true)"
  [ -z "$hit" ] || { echo "the forge token reached: $hit"; _qa_fj_down; return 1; }
  assert_contains "$(cat "$FJ_STDIN_LOG")" "$FJ_TOKEN" || { _qa_fj_down; return 1; }
  _qa_fj_down
}

test_a_forgejo_pr_by_a_stranger_is_not_recorded_and_nothing_is_said_on_it() {
  _qa_fj_setup
  local out rc=0
  out="$(STUB_FJ_LOGIN=stranger qa_record_pr "$T/ws" gizmo 7 "$QA_HEAD" 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { _qa_fj_down; return 1; }
  assert_contains "$out" "opened by 'stranger'" || { printf '%s\n' "$out"; _qa_fj_down; return 1; }
  [ ! -e "$T/ws/.cel/reviews/pr-7" ] || { echo "a stranger's PR got visuals"; _qa_fj_down; return 1; }
  [ ! -e "$(_qa_status_file "$T/ws" gizmo 7)" ] || { echo "a stranger's PR got a QA status"; _qa_fj_down; return 1; }
  [ ! -e "$T/units" ] || { echo "a stranger's PR started a preview"; _qa_fj_down; return 1; }
  if grep -q 'issues/7/comments' "$FJ_LOG"; then echo "a stranger's PR was commented on"; _qa_fj_down; return 1; fi
  _qa_fj_down
}

test_a_hash_route_page_is_recorded_like_any_other_page() {
  _qa_recorder_ready || { [ $? -eq 2 ] && return 0; return 1; }
  _qa_setup
  _qa_write_ws "        - name: top
          path: /index.html#top
          default: true"
  local out rc=0 h12="${QA_HEAD:0:12}"
  out="$(qa_record_pr "$T/ws" widget 7 "$QA_HEAD" 2>&1)" || rc=$?
  [ "$rc" -eq 0 ] || { printf '%s\n' "$out"; tail -n 20 "$T/ws/.cel/qa-record/widget-pr-7.log" 2>/dev/null; _qa_down; return 1; }
  [ -s "$(_qa_shots7)/top-after-$h12.png" ] || { echo "no after shot of the hash-route page: $(ls "$(_qa_shots7)" 2>&1 | tr '\n' ' ')"; _qa_down; return 1; }
  assert_eq "$(jq -r '[.pages[].name] | join(",")' "$(_qa_status7)")" top || { _qa_down; return 1; }
  _qa_down
}

test_qa_pages_takes_a_hash_route_and_refuses_dot_dot_hosts_spaces_and_control_characters() {
  T="$(mktemp -d)"; mkdir -p "$T/ws"
  local p out rc=0
  local -a good=("'/admin#tune/one'" "'/index.html#top'" "'/a_b~c.d?x=1&y=2#z'")
  local -a bad=("'/a/../b'" "'/a/%2e%2e/b'" "'//evil.example/x'" "'http://evil.example/x'" "'/a b'" "\"/a\\u0001b\"" "'/a#b#c'" "'/x#y z'" "'/x#%2e%2e'")
  for p in "${good[@]}"; do
    _qa_write_ws "        - name: home
          path: $p
          default: true"
    _qa_pages "$T/ws" widget >/dev/null 2>&1 || { echo "a valid page path was refused: $p"; rc=1; }
  done
  for p in "${bad[@]}"; do
    _qa_write_ws "        - name: home
          path: $p
          default: true"
    out="$(_qa_pages "$T/ws" widget 2>/dev/null)" && { echo "a page path was accepted: $p -> $out"; rc=1; }
  done
  rm -rf "$T"
  return "$rc"
}

# On Forgejo the tick skips a stranger's UI PR: nothing is launched for it, and nothing is marked checked.
test_the_steward_tick_never_starts_a_recording_of_a_stranger_forgejo_pr() {
  _qa_fj_setup
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/launched"\n' "$T" > "$T/record-bin"
  chmod +x "$T/record-bin"
  _qa_workspaces() { printf 'alpha\n'; }
  _qa_wsdir() { printf '%s\n' "$T/ws"; }
  forge_pr_list() { printf '[{"number":7,"head_sha":"%s","draft":false,"author":"stranger"}]\n' "$QA_HEAD"; }
  CEL_QA_RECORD_BIN="$T/record-bin" qa_record_tick
  sleep 1
  unset -f forge_pr_list
  [ ! -s "$T/launched" ] || { echo "the tick started a recording of a stranger's Forgejo PR: $(cat "$T/launched")"; _qa_fj_down; return 1; }
  [ ! -e "$T/ws/.cel/qa-record/gizmo-pr-7.checked" ] || { echo "a stranger's PR was marked checked"; _qa_fj_down; return 1; }
  _qa_fj_down
}

# On GitHub nothing changes: a colleague's PR with a UI change is picked up by the tick, as it always was.
test_the_steward_tick_picks_up_a_github_pr_by_another_account_with_write_access() {
  _qa_setup
  printf 'colleague\n' > "$T/author"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/launched"\n' "$T" > "$T/record-bin"
  chmod +x "$T/record-bin"
  _qa_workspaces() { printf 'alpha\n'; }
  _qa_wsdir() { printf '%s\n' "$T/ws"; }
  CEL_QA_RECORD_BIN="$T/record-bin" qa_record_tick
  local i
  for i in $(seq 1 50); do [ -s "$T/launched" ] && break; sleep 0.2; done
  assert_eq "$(cat "$T/launched" 2>/dev/null)" "qa record widget#7 --workspace alpha --head $QA_HEAD" || { _qa_down; return 1; }
  _qa_down
}

test_a_recorder_killed_mid_capture_leaves_no_chrome_profile_or_lock() {
  _qa_recorder_ready || { [ $? -eq 2 ] && return 0; return 1; }
  local W port srv cfg cap i p rc=0 holders=""
  W="$(mktemp -d /tmp/cel-qa-kill.XXXXXX)"; mkdir -p "$W/tmp" "$W/shots"
  printf '<!doctype html><title>fixture</title><h1>fixture</h1><p>some text</p>\n' > "$W/index.html"
  port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
  (cd "$W" && exec python3 -m http.server "$port" --bind 127.0.0.1 >/dev/null 2>&1) &
  srv=$!
  for i in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:$port/" && break; sleep 0.2; done
  cfg="$W/config.json"
  jq -n --arg shots "$W/shots" --arg url "http://127.0.0.1:$port/index.html" \
    '{shots: $shots, tag: "abcdef012345", seconds: 30, width: 1280, height: 800, pages: [{name: "home", before: null, after: $url}]}' > "$cfg"
  exec 9>>"$W/qa-record.lock"
  if ! flock -n 9; then echo "the test could not take its own lock"; _qa_killed_down "$W" "$srv"; return 1; fi
  CEL_QA_SCRATCH="$W/tmp" _qa_capture "$cfg" "$W/log" >/dev/null 2>&1 &
  cap=$!
  for i in $(seq 1 150); do find "$W/tmp" -mindepth 2 -name DevToolsActivePort 2>/dev/null | grep -q . && break; sleep 0.2; done
  find "$W/tmp" -mindepth 2 -name DevToolsActivePort 2>/dev/null | grep -q . || { echo "Chrome never opened its debugging port on the fixture"; rc=1; }
  sleep 3
  for p in $(pgrep -f -- "$W/tmp/"; pgrep -f -- "$cfg"); do
    if ls -l "/proc/$p/fd" 2>/dev/null | grep -q qa-record.lock; then holders="$holders $p"; fi
  done
  [ -z "$holders" ] || { echo "recorder processes hold the box's recording lock:$holders"; rc=1; }
  pkill -TERM -f -- "$cfg" 2>/dev/null || true
  wait "$cap" 2>/dev/null || true
  exec 9>&-
  for i in $(seq 1 50); do pgrep -f -- "$W/tmp/" >/dev/null || break; sleep 0.2; done
  if pgrep -f -- "$W/tmp/" >/dev/null; then
    echo "Chrome still runs in the recorder's folder after it was killed: $(pgrep -af -- "$W/tmp/" | head -c 200)"; rc=1
  fi
  if [ -n "$(ls -A "$W/tmp")" ]; then echo "left after the kill: $(ls -A "$W/tmp" | tr '\n' ' ')"; rc=1; fi
  if ! ( exec 8>>"$W/qa-record.lock"; flock -n 8 ); then echo "the box's recording lock is still held after the kill"; rc=1; fi
  _qa_killed_down "$W" "$srv"
  return "$rc"
}

# THE QA STATUS IS HOST STATE: an agent's shell command naming its folder, or an edit under it, is refused (the recorder is
# the only writer); the recording command itself is not. lib/guard.sh _guard_cmd_reaches_qa_state, _guard_qa_state_path.
test_the_guard_refuses_an_agent_the_qa_status_folder_and_nothing_else() {
  local out
  out="$(source "$CEL_ROOT/lib/guard.sh"; guard_classify solo "printf '{\"status\":\"ok\"}' > $XDG_STATE_HOME/cel/qa-record/x/widget-pr-7.json")"
  assert_contains "$out" "the QA recording's status" || return 1
  out="$(source "$CEL_ROOT/lib/guard.sh"; guard_classify_path solo "$XDG_STATE_HOME/cel/qa-record/x/widget-pr-7.json")"
  assert_contains "$out" "deny" || return 1
  out="$(source "$CEL_ROOT/lib/guard.sh"; guard_classify solo "cel qa record widget#7")"
  assert_eq "$out" allow || return 1
}

# A WRITE REACHED THROUGH A VARIABLE: the line gives the folder's parent a name and writes under it with the folder's own
# name in the text (`d=~/.local/state/cel; echo ... > "$d/qa-record/..."`), or the folder itself is a variable, or a glob
# names it, or a tee, install, cp or mv writes there. Each is refused as the folder is when a line names it whole
# (_guard_cmd_reaches_qa_state reads the line with each value it gives spelt out). Reading the parent folder is not this.
test_the_guard_refuses_a_qa_status_write_reached_through_a_variable_the_line_sets() {
  local h c out rc=0
  local -a lines=()
  h="$(mktemp -d)" || return 1
  while IFS= read -r c; do lines+=("$c"); done <<'LINES'
d=~/.local/state/cel; echo '{}' > "$d/qa-record/0123456789abcdef/widget-pr-7.json"
d=$HOME/.local/state/cel; echo '{}' > "$d/qa-record/abc/widget-pr-7.json"
d=~/.local/state/cel; echo '{}' > "${d}/qa-record/abc/widget-pr-7.json"
d=~/.local/state/cel/qa-record; echo '{}' > "$d/abc/widget-pr-7.json"
d=~/.local/state/cel; tee "$d/qa-record/abc/widget-pr-7.json" < /tmp/ok.json
d=~/.local/state/cel; install -D /tmp/ok.json "$d/qa-record/abc/widget-pr-7.json"
d=~/.local/state/cel; cp /tmp/ok.json "$d/qa-record/abc/widget-pr-7.json"
d=~/.local/state/cel; mv /tmp/ok.json "$d/qa-rec?rd/abc/widget-pr-7.json"
d=~/.local/state; echo '{}' > "$d/cel/qa-record/abc/widget-pr-7.json"
d=~/.local/state/cel; cat "$d/qa-record/abc/widget-pr-7.json"
d=~/.local/state/cel/qa-record; ls "$d"
LINES
  for c in "${lines[@]}"; do
    out="$(export HOME="$h"; unset XDG_STATE_HOME; source "$CEL_ROOT/lib/guard.sh"; guard_classify solo "$c")"
    case "$out" in *"the QA recording's status"*) ;; *) echo "allowed: $c"; rc=1 ;; esac
  done
  out="$(export HOME="$h"; unset XDG_STATE_HOME; source "$CEL_ROOT/lib/guard.sh"; guard_classify solo 'd=~/.local/state/cel; ls "$d"')"
  assert_eq "$out" allow || rc=1
  rm -rf "$h"
  return "$rc"
}

# A WRITE THROUGH EVAL is the command eval's arguments spell: a cd in them moves the commands after it, so a write that names
# the status folder only from there is refused - quoted or not, the directory from a substitution, inside a substitution. An
# eval of a harmless command, and one that lists the folder's parent, stay allowed.
test_the_guard_refuses_a_qa_status_write_through_eval() {
  local c out rc=0
  local -a lines=(
    "eval \"cd $XDG_STATE_HOME/cel && echo '{}' > qa-record/abc/widget-pr-7.json\""
    "eval cd $XDG_STATE_HOME/cel && echo '{}' > qa-record/abc/widget-pr-7.json"
    "eval cd \$(printf %s $XDG_STATE_HOME/cel) && cp /tmp/ok.json qa-record/abc/widget-pr-7.json"
    "x=\$(eval \"cd $XDG_STATE_HOME/cel; tee qa-record/abc/widget-pr-7.json < /tmp/ok.json\")"
  )
  for c in "${lines[@]}"; do
    out="$(source "$CEL_ROOT/lib/guard.sh"; guard_classify solo "$c")"
    case "$out" in *"the QA recording's status"*) ;; *) echo "allowed: $c"; rc=1 ;; esac
  done
  for c in 'eval "echo hi"' "eval \"cd $XDG_STATE_HOME/cel && ls\""; do
    out="$(source "$CEL_ROOT/lib/guard.sh"; guard_classify solo "$c")"
    [ "$out" = allow ] || { echo "refused: $c ($out)"; rc=1; }
  done
  return "$rc"
}
