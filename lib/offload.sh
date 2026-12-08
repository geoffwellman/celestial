# shellcheck shell=bash
# HEAVY WORK GOES WHERE THE BOX CAN AFFORD IT. `cel box offload -- <cmd>`
# runs a heavy command for a checkout either here, in the box's build slot as
# `cel box build-slot` does, or in the repo's sandbox (Daytona), and always
# says which and why (docs/sandboxes.md "Offloading heavy work"). The rules,
# owner-approved 2026-12-06:
#   - it goes to the sandbox when the command is a known heavy class (a
#     whole-workspace or release cargo build/test, a repo's full test runner,
#     gradle, a docker build) or the caller says --heavy; or when the box is
#     under pressure (MemAvailable under 4 GiB, or every build slot held with
#     at least one build waiting);
#   - it stays here when the command is scoped (cargo -p, a test name, one
#     test file), needs this box (Rex, the dashboard, the gateway, a device,
#     a secret), or the sandbox cannot take it (Daytona not set up, the
#     month's spend at its ceiling, the owner stopped the repo's sandbox, or
#     uncommitted changes or untracked files that would not reach it).
# A RUN THE SANDBOX WAS WANTED FOR AND DID NOT GET IS NEVER SILENT (owner,
# 2026-12-08: a first boot outlasted the create, the heavy command ran here
# and the line saying so was missed). With --heavy the caller insists on the
# sandbox: when it cannot go there - at the decision, or because the sandbox
# did not start it - nothing runs here and the exit is 125, unless he also
# said --allow-local. Any other run that falls back to this box says so on a
# line of its own, with the reason, before the command's output and again
# after it.
# The sandbox half - shipping the commit, the run, the ledger row - is the
# runtime's `cel sandbox offload`; every run is booked with its reason.
[ -n "${_CEL_OFFLOAD:-}" ] && return 0
_CEL_OFFLOAD=1
# shellcheck source=lib/common.sh
. "${BASH_SOURCE[0]%/*}/common.sh"
# shellcheck source=lib/boxguard.sh
. "${BASH_SOURCE[0]%/*}/boxguard.sh"

# The pressure line: MemAvailable under it sends work away (box.offload_available_mb).
offload_min_avail_mb() { _boxguard_box_cfg OFFLOAD_AVAIL_MB offload_available_mb 4096; }

# The program a command line really runs: past `env`, `VAR=value` words,
# `time`, `nice`, `nohup` and `timeout <secs>`. Prints its index in "$@".
_offload_prog_at() {
  local i=1 n=$# w
  while [ "$i" -le "$n" ]; do
    w="${!i}"
    case "$w" in
      env|time|nice|nohup|command|exec) i=$((i + 1)) ;;
      timeout) i=$((i + 2)) ;;
      -*|*=*) i=$((i + 1)) ;;
      *) break ;;
    esac
  done
  printf '%s' "$i"
}

# The program alone, never its arguments (they can carry anything): what the
# ledger and the decision line name (`cargo`, `bash`).
offload_what() {
  local at; at="$(_offload_prog_at "$@")"
  local prog="${!at:-}"
  prog="${prog##*/}"
  [[ "$prog" =~ ^[A-Za-z0-9._+-]{1,64}$ ]] || prog="a command"
  printf '%s' "$prog"
}

# A secret on the line: why (never the word itself), or nothing. By name (a
# token, key or password variable, a credentials file), by an env file
# (`--env-file`, `.env`, `source .env`, also inside an `sh -c` line), and by
# the shape of a value: GitHub (ghp_, gho_, github_pat_...), OpenAI and
# Anthropic (sk-, sk-ant-), AWS (AKIA...), Slack (xox?-), a JWT (eyJ...), and
# long hex (past a 40-digit commit id) or base64-like runs.
_offload_secret() {
  local w u m
  local re_val='(gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|sk-ant-[A-Za-z0-9_-]{10,}|(^|[^A-Za-z0-9])sk-[A-Za-z0-9_-]{20,}|AKIA[0-9A-Z]{16}|xox[abposr]-[A-Za-z0-9-]{10,}|eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,})'
  local re_hex='[0-9a-fA-F]{41,}' re_b64='[A-Za-z0-9+_=-]{40,}'
  local re_env='(^|[[:space:]/;&|<=])\.env(\.[[:alnum:]_-]+)?($|[[:space:];&|>)])'
  for w in "$@"; do
    u="${w^^}"
    case "$u" in
      *TOKEN*|*SECRET*|*PASSWORD*|*PASSWD*|*API_KEY*|*APIKEY*|*PRIVATE_KEY*|*ACCESS_KEY*)
        printf 'a secret (a token, key or password variable)'; return 0 ;;
      *.SSH*|*.GIT-CREDENTIALS*|*.NETRC*|*CREDENTIALS.JSON*|*/.AWS*|*GCLOUD*)
        printf 'a credentials file'; return 0 ;;
    esac
    case "$w" in
      --env-file|--env-file=*|*" --env-file"*) printf 'an env file (--env-file)'; return 0 ;;
    esac
    if [[ $w =~ $re_env ]]; then printf 'an env file (.env)'; return 0; fi
    if [[ $w =~ $re_val ]]; then printf 'a credential (by the shape of its value)'; return 0; fi
    if [[ $w =~ $re_hex ]]; then printf 'a credential (a long hex value)'; return 0; fi
    if [[ $w =~ $re_b64 ]]; then
      m="${BASH_REMATCH[0]}"
      if [[ $m =~ [A-Z] && $m =~ [a-z] && $m =~ [0-9] ]]; then
        printf 'a credential (a long encoded value)'; return 0
      fi
    fi
  done
  return 1
}

# Why the command needs this box, or nothing.
_offload_box_only() {
  local why at prog w s=" $* "
  if why="$(_offload_secret "$@")"; then printf 'it names %s, and keys never go into a sandbox' "$why"; return 0; fi
  at="$(_offload_prog_at "$@")"; prog="${!at:-}"; prog="${prog##*/}"
  case "$prog" in
    rex|herdr|tmux|screen) printf 'it drives this box'\''s Rex or terminal sessions'; return 0 ;;
    cel|cel-agent) printf 'it is a cel command (agents, mail, the dashboard and the gateway live on this box)'; return 0 ;;
    systemctl|journalctl|loginctl) printf 'it drives this box'\''s services'; return 0 ;;
    ssh|scp|sftp|rsync|gh|tea|wrangler|cloudflared|aws|gcloud|az|op|vault|kubectl|npx-publish)
      printf 'it needs credentials, and keys never go into a sandbox'; return 0 ;;
    adb|fastboot|xcrun|ios-deploy|lsusb|emulator|idevice*) printf 'it needs a device attached to this box'; return 0 ;;
  esac
  case "$s" in
    *" git push "*|*" git fetch "*|*" git pull "*|*" npm publish "*|*" cargo publish "*)
      printf 'it needs credentials, and keys never go into a sandbox'; return 0 ;;
    *" docker run "*|*" docker exec "*|*" docker compose "*|*" docker ps "*|*" docker start "*|*" docker stop "*)
      printf 'it drives this box'\''s Docker'; return 0 ;;
  esac
  for w in "$@"; do
    case "$w" in
      /dev/null|/dev/stdout|/dev/stderr) ;;
      /dev/*) printf 'it needs a device of this box'; return 0 ;;
      *localhost*|*127.0.0.1*|*'[::1]'*|*0.0.0.0*) printf 'it reaches a service on this box (localhost: the gateway, the dashboard)'; return 0 ;;
      *tools/dash*) printf 'it needs the live dashboard'; return 0 ;;
    esac
  done
  return 1
}

# "scoped<TAB>why", "heavy<TAB>why" or "plain<TAB>" for a command line.
offload_classify() {
  local at prog sub w i after=0
  at="$(_offload_prog_at "$@")"; prog="${!at:-}"
  # `sh -c '<line>'` / `bash -c`: the line it runs, word by word.
  case "${prog##*/}" in
    sh|bash|dash|zsh)
      i=$((at + 1))
      if [ "${!i:-}" = "-c" ]; then
        i=$((at + 2)); local -a words; read -ra words <<<"${!i:-}"
        offload_classify "${words[@]}"; return
      fi
      # bash <script> args: the script is the program
      at=$((at + 1)); prog="${!at:-}" ;;
  esac
  local -a rest=("${@:$((at + 1))}")
  case "${prog##*/}" in
    cargo)
      sub="${rest[0]:-}"
      [ "$sub" = nextest ] && sub="nextest ${rest[1]:-}"
      local release=0 ws=0 filter=""
      for ((i = 1; i < ${#rest[@]}; i++)); do
        w="${rest[$i]}"
        [ "$sub" = "nextest run" ] && [ "$i" -eq 1 ] && continue
        if [ "$after" -eq 1 ]; then case "$w" in -*) ;; *) filter="a test name after --" ;; esac; continue; fi
        case "$w" in
          --) after=1 ;;
          -p|--package|-p*|--package=*) printf 'scoped\tit is scoped to one package (-p)'; return ;;
          --test|--lib|--bin|--example|--bench|--test=*|--bin=*|--example=*|--bench=*|--doc)
            printf 'scoped\tit is scoped to one target (%s)' "${w%%=*}"; return ;;
          --release|-r) release=1 ;;
          --workspace|--all) ws=1 ;;
          --manifest-path|--target|--target-dir|--features|-F|-j|--jobs|--profile|--color|--message-format|-Z) i=$((i + 1)) ;;
          -*) ;;
          *) case "$sub" in test|"nextest run"|bench) filter="a test name" ;; esac ;;
        esac
      done
      if [ -n "$filter" ]; then printf 'scoped\tit is scoped to %s' "$filter"; return; fi
      case "$sub" in
        build|test|bench|"nextest run")
          if [ "$release" -eq 1 ]; then printf 'heavy\ta heavy class: a release cargo %s' "$sub"
          elif [ "$ws" -eq 1 ]; then printf 'heavy\ta heavy class: a whole-workspace cargo %s' "$sub"
          else printf 'heavy\ta heavy class: cargo %s of the whole package or workspace' "$sub"; fi
          return ;;
      esac
      if [ "$release" -eq 1 ]; then printf 'heavy\ta heavy class: a release cargo %s' "$sub"; return; fi
      printf 'plain\t'; return ;;
    gradle|gradlew)
      for w in "${rest[@]}"; do
        case "$w" in --tests|--tests=*) printf 'scoped\tit is scoped to one test (--tests)'; return ;; esac
      done
      printf 'heavy\ta heavy class: a gradle build'; return ;;
    docker)
      case "${rest[0]:-} ${rest[1]:-}" in
        "build "*|"buildx build"|"image build") printf 'heavy\ta heavy class: a docker build'; return ;;
      esac
      printf 'plain\t'; return ;;
    run.sh)
      for w in "${rest[@]}"; do
        case "$w" in
          --no-lock|--list) ;;
          *) printf 'scoped\tit is scoped to one test file or filter'; return ;;
        esac
      done
      case "$prog" in
        tests/run.sh|./tests/run.sh|*/tests/run.sh) printf "heavy\ta heavy class: the repo's full test runner"; return ;;
      esac
      printf 'plain\t'; return ;;
    make|just)
      case "${rest[0]:-}" in
        test|check|ci) [ ${#rest[@]} -eq 1 ] && { printf "heavy\ta heavy class: the repo's full test runner (%s %s)" "${prog##*/}" "${rest[0]}"; return; } ;;
      esac
      printf 'plain\t'; return ;;
    npm|pnpm|yarn|bun)
      local -a targs=()
      case "${rest[0]:-} ${rest[1]:-}" in
        "test "*) targs=("${rest[@]:1}") ;;
        "run test") targs=("${rest[@]:2}") ;;
        *) printf 'plain\t'; return ;;
      esac
      for w in "${targs[@]}"; do
        case "$w" in -*) ;; *) printf 'scoped\tit is scoped to one test file or filter'; return ;; esac
      done
      printf "heavy\ta heavy class: the repo's full test runner (%s test)" "${prog##*/}"; return ;;
    pytest|py.test)
      for w in "${rest[@]}"; do case "$w" in -*) ;; *) printf 'scoped\tit is scoped to one test file or filter'; return ;; esac; done
      for w in "${rest[@]}"; do case "$w" in -k) printf 'scoped\tit is scoped to a test filter (-k)'; return ;; esac; done
      printf "heavy\ta heavy class: the repo's full test runner (pytest)"; return ;;
    go)
      [ "${rest[0]:-}" = test ] && [ "${rest[*]}" = "test ./..." ] && { printf "heavy\ta heavy class: the repo's full test runner (go test ./...)"; return; }
      printf 'plain\t'; return ;;
  esac
  printf 'plain\t'
}

# Why the box is under pressure, or nothing (status 1).
offload_pressure() {
  local avail swap line held slots waiting
  read -r avail swap <<<"$(boxguard_read)"
  line="$(offload_min_avail_mb)"
  if [ "${avail:--1}" -ge 0 ] && [ "$avail" -lt "$line" ]; then
    printf 'the box is under pressure: %s GB free, under the %s GB line' "$(_boxguard_gb "$avail")" "$(_boxguard_gb "$line")"
    return 0
  fi
  slots="$(boxguard_build_slots)"; [ "$slots" -ge 1 ] || slots=1
  held="$(boxguard_slots_held "$(_boxguard_slot_dir)" "$slots")"
  if [ "$held" -ge "$slots" ]; then
    waiting="$(boxguard_slot_waiters)"
    if [ "$waiting" -ge 1 ]; then
      printf 'the box is under pressure: the build slot is held and %s wait for it' "$waiting"
      return 0
    fi
  fi
  return 1
}

_offload_say() { printf 'cel box offload: %s\n' "$*" >&2; }
_offload_refuse() { # <why the sandbox does not get it>
  _offload_say "NOT RUN - --heavy asks for the sandbox, and $1. Nothing ran on this box: fix that, or let it run here with --allow-local"
}

cmd_offload() { # [flags] -- <command...>
  local heavy=0 local_=0 allow=0 dry=0 noslot=0 repo="" provider="" timeout="" image="" to=""
  local -a arts=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --heavy) heavy=1 ;;
      --local) local_=1 ;;
      --allow-local) allow=1 ;;
      --dry-run) dry=1 ;;
      --no-slot) noslot=1 ;;
      --repo) repo="${2:-}"; shift ;;
      --provider) provider="${2:-}"; shift ;;
      --timeout) timeout="${2:-}"; shift ;;
      --image) image="${2:-}"; shift ;;
      --artifact) arts+=("${2:-}"); shift ;;
      --artifact-to) to="${2:-}"; shift ;;
      --) shift; break ;;
      -h|--help)
        cat <<'TXT'
usage: cel box offload [--heavy [--allow-local]|--local] [--repo PATH] [--provider daytona] [--timeout S]
                       [--artifact PATH]... [--artifact-to DIR] [--image I] [--no-slot] [--dry-run] -- <command...>
Runs a heavy command here (in the build slot) or in the repo's sandbox, and says which and why.
--heavy insists on the sandbox: when it cannot take the command, nothing runs (exit 125) unless
--allow-local lets it run here. Any run that falls back to this box says so on a line of its own.
TXT
        return 0 ;;
      *) die "cel box offload: unknown option '$1' (the command goes after --)" ;;
    esac
    shift
  done
  [ $# -gt 0 ] || die "usage: cel box offload [--heavy [--allow-local]|--local] [options] -- <command...>"
  [ -n "$provider" ] || provider="$(cel_config_get sandbox offload_provider 2>/dev/null || true)"
  provider="${provider:-daytona}"
  local subdir="" top
  if [ -z "$repo" ]; then
    top="$(git rev-parse --show-toplevel 2>/dev/null)" || top=""
    subdir="$(git rev-parse --show-prefix 2>/dev/null)" || subdir=""
    repo="$top"
  fi
  subdir="${subdir%/}"

  # The decision: where, and why. `nope`: why the sandbox, wanted, does not
  # get it.
  local where=here why cls cwhy box nope=""
  local what; what="$(offload_what "$@")"
  IFS=$'\t' read -r cls cwhy <<<"$(offload_classify "$@")"
  if box="$(_offload_box_only "$@")"; then
    why="it needs this box: $box"
    # --heavy asks for the sandbox all the same: that is why it is not run.
    if [ "$heavy" -eq 1 ] && [ "$local_" -eq 0 ]; then nope="$why" why="--heavy: the caller says it is heavy"; fi
  elif [ "$local_" -eq 1 ]; then why="--local: the caller keeps it here"
  elif [ "$heavy" -eq 1 ]; then where=sandbox why="--heavy: the caller says it is heavy"
  elif [ "$cls" = scoped ]; then why="$cwhy"
  elif [ "$cls" = heavy ]; then where=sandbox why="$cwhy"
  elif why="$(offload_pressure)"; then where=sandbox
  else why="not a heavy class and the box is not under pressure"
  fi
  if [ "$where" = sandbox ]; then
    local dirty js errf; errf="$(mktemp)"
    local -a chk=(--provider "$provider" --repo "$repo" --workspace "${CEL_INBOX_WS:--}")
    [ -n "$image" ] && chk+=(--image "$image")
    if [ -z "$repo" ]; then nope="it is not run in a git checkout"
    elif dirty="$(git -C "$repo" status --porcelain --untracked-files=normal 2>/dev/null | wc -l)" && [ "$dirty" -gt 0 ]; then
      nope="$dirty uncommitted change(s) or untracked file(s) would not reach the sandbox, which runs $(git -C "$repo" rev-parse --short HEAD) - commit them (or ignore them) to offload"
    elif ! js="$("$CEL_ROOT/bin/cel" sandbox offload check "${chk[@]}" 2>"$errf")"; then
      nope="the sandbox runtime could not be asked: $(tail -1 "$errf")"
    elif [ "$(jq -r '.ok' <<<"$js" 2>/dev/null || true)" != true ]; then
      nope="$(jq -r '.why // empty' <<<"$js" 2>/dev/null || true)"
      nope="${nope:-the sandbox runtime gave no answer it could read}"
    fi
    rm -f "$errf"
  fi
  local how="build slot"; [ "$noslot" -eq 1 ] && how="directly"
  if [ -n "$nope" ]; then
    if [ "$heavy" -eq 1 ] && [ "$allow" -eq 0 ]; then _offload_refuse "$nope"; return 125; fi
    where=here why="wanted the sandbox ($why), but $nope"
  fi
  if [ "$where" = sandbox ]; then _offload_say "sandbox ($provider) - $why"
  else _offload_say "here ($how) - $why"; fi
  if [ -n "$nope" ]; then _offload_say "FALLBACK - this runs on this box, not in the sandbox: $nope"; fi
  [ "$dry" -eq 1 ] && return 0

  local owner="${CEL_INBOX_ME:-offload}" rc=0 t0
  if [ "$where" = sandbox ]; then
    local rep; rep="$(mktemp)"
    local -a args=(--provider "$provider" --repo "$repo" --subdir "$subdir" --why "$why" --what "$what"
                   --owner "$owner" --workspace "${CEL_INBOX_WS:--}" --report "$rep")
    [ -n "$timeout" ] && args+=(--timeout "$timeout")
    [ -n "$image" ] && args+=(--image "$image")
    [ -n "$to" ] && args+=(--artifact-to "$to")
    local a; for a in "${arts[@]}"; do args+=(--artifact "$a"); done
    "$CEL_ROOT/bin/cel" sandbox offload run "${args[@]}" -- "$@" || rc=$?
    # Nothing ran there: with --heavy it is not run at all; else it runs here
    # instead, said so.
    if [ -s "$rep" ] && [ "$(jq -r '.started' "$rep" 2>/dev/null)" = false ]; then
      nope="it could not run it: $(jq -r '.error // "no reason given"' "$rep" 2>/dev/null || true)"
      rm -f "$rep"
      if [ "$heavy" -eq 1 ] && [ "$allow" -eq 0 ]; then _offload_refuse "$nope"; return 125; fi
      why="wanted the sandbox ($why), but $nope"
      _offload_say "here ($how) - $why"
      _offload_say "FALLBACK - this runs on this box, not in the sandbox: $nope"
    else
      rm -f "$rep"
      return "$rc"
    fi
  fi
  rc=0; t0="$(date +%s)"
  if [ "$noslot" -eq 1 ]; then "$@" || rc=$?
  else cmd_build_slot "$@" || rc=$?; fi
  if [ -n "$nope" ]; then
    _offload_say "FALLBACK - exit $rc after $(( $(date +%s) - t0 ))s on this box, not in the sandbox: $nope"
  fi
  if [ -n "$repo" ] && ! "$CEL_ROOT/bin/cel" sandbox offload record --repo "$repo" --why "$why" --what "$what" \
      --owner "$owner" --exit "$rc" --took "$(( $(date +%s) - t0 ))" >/dev/null 2>&1; then
    _offload_say "the run was not booked in the spend ledger (no sandbox runtime?)"
  fi
  return "$rc"
}
