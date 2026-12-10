# shellcheck shell=bash
# cel pages / cel publish - the plane's own artifact hosting. Documents live
# in one flat directory on this box and are served over the tailnet by a
# zero-dependency node server; publishing is just copying a file in and
# printing its URL. Same name, same URL: republishing updates in place, like
# an artifact redeploy but on hardware you own.
[ -n "${_CEL_PAGES:-}" ] && return 0
_CEL_PAGES=1
# shellcheck source=lib/common.sh
. "${BASH_SOURCE[0]%/*}/common.sh"
# shellcheck source=lib/registry.sh
. "${BASH_SOURCE[0]%/*}/registry.sh"
# shellcheck source=lib/workspace.sh
. "${BASH_SOURCE[0]%/*}/workspace.sh"

_pages_root() { printf '%s' "${CEL_PAGES_ROOT:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/pages}"; }

# Which workspace a document was published FROM, or empty.
#
# The document root stays flat and box-wide - one namespace, one server - but
# a page with no idea where it came from cannot be filtered, cannot be pushed
# to the right repo, and cannot be protected from another workspace's page of
# the same name. The answer is derived, never asked for: `cel publish` is
# typed by agents, and a flag they must remember is a flag they will forget.
#
# Three ways a publisher's cwd names a workspace, most direct first:
#   1. inside the workspace tree          ~/ws/alpha, ~/ws/alpha/repos/x
#   2. a worker's worktree                ~/.herdr/worktrees/<repo>/<branch>
#      - <repo> is declared by exactly one workspace
#   3. an agent scratchpad                /tmp/claude-<uid>/-home-you-ws-alpha/...
#      - the harness mangles the project dir into one path segment by
#        replacing / with -. Rather than parse that ambiguous form back into a
#        path, mangle each KNOWN workspace path the same way and look for it:
#        exact, and wrong only if two workspace paths mangle alike.
_pages_workspace() { # [dir] -> name | ""
  local d="${1:-$PWD}" n p wt repo
  if n="$(ws_current "$d" 2>/dev/null)" && [ -n "$n" ]; then
    ws_name "$n"; return 0
  fi
  wt="${CEL_WORKTREES:-$HOME/.herdr/worktrees}"
  case "$d" in
    "$wt"/*)
      repo="${d#"$wt"/}"; repo="${repo%%/*}"
      # AMBIGUITY IS NOT A TIE TO BREAK. Worktrees are per repo NAME, not per
      # workspace, so when two registered workspaces declare the same repo the
      # path cannot say which one spawned this worker. Attribution drives both
      # the filter and the collision rule: unattributed is honest; wrong is not.
      local hits="" 
      while read -r n; do
        [ -n "$n" ] || continue
        p="$(registry_path "$n")"; [ -d "$p" ] || continue
        if ws_repo_names "$p" 2>/dev/null | grep -qxF "$repo"; then
          hits="${hits:+$hits }$n"
        fi
      done < <(registry_names)
      case "$hits" in
        '') ;;
        *\ *) return 0 ;;                  # more than one claimant: say nothing
        *) printf '%s' "$hits"; return 0 ;;
      esac
      ;;
  esac
  while read -r n; do
    [ -n "$n" ] || continue
    p="$(registry_path "$n")"; [ -n "$p" ] || continue
    local m; m="$(printf '%s' "$p" | tr '/' '-')"
    # A WHOLE PATH SEGMENT, not a substring: `/home/me/ws/a` mangles to
    # `-home-me-ws-a`, a prefix of alpha's `-home-me-ws-alpha`, so a substring
    # match would attribute alpha's pages to workspace a.
    case "$d" in */"$m"|*/"$m"/*) printf '%s' "$n"; return 0;; esac
  done < <(registry_names)
  return 0
}

# What workspace owns the document already sitting at <name>, or empty for
# "nobody" (never published, or published before attribution existed).
_pages_owner() { # <root> <name>
  local f="$1/.meta/$2.json"
  [ -f "$f" ] || return 0
  jq -r '.workspace // ""' "$f" 2>/dev/null || true
}
_pages_port() { printf '%s' "${CEL_PAGES_PORT:-7780}"; }

# The public tier is a SEPARATE root and server: nothing crosses from the
# tailnet-private tier without an explicit --public at publish time.
_pages_public_root() { printf '%s' "${CEL_PAGES_PUBLIC_ROOT:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/pages-public}"; }
_pages_public_port() { printf '%s' "${CEL_PAGES_PUBLIC_PORT:-7781}"; }

# Where a public share is reachable from, most durable first:
#   1. CEL_PAGES_PUBLIC_URL      - an explicit hostname (your own domain, a
#                                  named cloudflare tunnel, a reverse proxy)
#   2. the live tunnel URL       - written by `cel pages tunnel`, which works
#                                  with no account and no tailscale
#   3. the tailscale funnel name - when tailscale happens to be present
#   4. loopback                  - honest fallback: nothing is public yet
# Tailscale is therefore ONE option, never a requirement: a laptop with
# cloudflared (or any tunnel that prints a URL) shares publicly just fine.
_pages_tunnel_url_file() { printf '%s' "${CEL_PAGES_TUNNEL_URL_FILE:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/pages-tunnel.url}"; }

_pages_public_url() {
  if [ -n "${CEL_PAGES_PUBLIC_URL:-}" ]; then printf '%s' "${CEL_PAGES_PUBLIC_URL%/}"; return 0; fi
  local f; f="$(_pages_tunnel_url_file)"
  if [ -s "$f" ]; then
    local u; u="$(tr -d '[:space:]' < "$f")"
    [ -n "$u" ] && { printf '%s' "${u%/}"; return 0; }
  fi
  local dns
  dns="$(tailscale status --json 2>/dev/null | jq -r '.Self.DNSName // empty' 2>/dev/null)"
  dns="${dns%.}"
  [ -n "$dns" ] && printf 'https://%s' "$dns" || printf 'http://127.0.0.1:%s' "$(_pages_public_port)"
}

# The private tier binds the tailscale address when there is one, so other
# devices on the tailnet can read it; on a plain laptop it is loopback, which
# is exactly right - private means private to this machine.
_pages_host() {
  if [ -n "${CEL_PAGES_HOST:-}" ]; then printf '%s' "$CEL_PAGES_HOST"; return 0; fi
  local ip; ip="$(tailnet_ip)"
  printf '%s' "${ip:-127.0.0.1}"
}

# Box services, not workspace services: one pages server per machine, so no
# workspace layout owns them. `--ensure` is the supervision hook - idempotent,
# detached, logs to ~/.local/share/cel/logs - and the steward calls it every
# tick, which is what makes a dead server come back without a human noticing.
_pages_log_dir() { printf '%s' "${CEL_PAGES_LOG_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/logs}"; }

# The private server's record that it is waiting for the tailnet address
# (tailnet_wait), one per port, beside its log.
_pages_wait_file() { printf '%s/pages-%s.waiting' "$(_pages_log_dir)" "$1"; }

_pages_unit() { if [ "$1" = 1 ]; then printf cel-pages-public; else printf cel-pages; fi; }

# A user manager to run the servers under; under the suite only a fixture
# (CEL_SYSTEMD_DIR, stub systemctl) counts, never the live one.
_pages_have_unit() {
  if [ -n "${CEL_TESTING:-}" ] && [ -z "${CEL_SYSTEMD_DIR:-}" ]; then return 1; fi
  have systemctl || return 1
  systemctl --user show-environment >/dev/null 2>&1
}

_pages_unit_dir() { printf '%s' "${CEL_SYSTEMD_DIR:-$HOME/.config/systemd/user}"; }

# One Environment= directive, quoted the way systemd unquotes it: a value
# holding a quote, a backslash, a % (a specifier) or a line break stays one
# value instead of closing the quote or starting a directive of its own.
_pages_unit_env() { # <name> <value>
  local v="$2"
  v="${v//\\/\\\\}"; v="${v//\"/\\\"}"; v="${v//\%/%%}"
  v="${v//$'\n'/\\n}"; v="${v//$'\r'/\\r}"
  printf 'Environment="%s=%s"' "$1" "$v"
}

# The unit text: PATH fixed (node is not on systemd's), CEL_PAGES_* carried
# from whoever ensured it, so a configured port survives a restart.
pages_unit_text() { # <log> [--public]
  local log="$1" v env=""; shift
  for v in $(compgen -e); do
    case "$v" in CEL_PAGES_*) env="$env"$'\n'"$(_pages_unit_env "$v" "${!v}")" ;; esac
  done
  printf '%s' "[Unit]
Description=celestial pages server$([ "${1:-}" = --public ] && printf ' (public)')
After=network-online.target

[Service]
Type=simple
WorkingDirectory=$HOME
Environment=\"PATH=$HOME/.local/share/mise/shims:$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin\"$env
ExecStart=$CEL_ROOT/bin/cel pages${1:+ $1}
Restart=on-failure
RestartSec=3
StandardOutput=append:$log
StandardError=append:$log

[Install]
WantedBy=default.target
"
}

# Only the installed plane writes the unit (lib/common.sh): from any other
# checkout a changed unit is left as it is, said, and this fails.
_PAGES_UNIT_CHANGED=0
_pages_unit_install() { # <unit> <log> [--public]
  local unit="$1" dir f new; shift
  dir="$(_pages_unit_dir)"; f="$dir/$unit.service"
  new="$(pages_unit_text "$@")"
  _PAGES_UNIT_CHANGED=0
  if [ ! -f "$f" ] || [ "$(cat "$f")" != "$new" ]; then
    if ! cel_box_units_writable; then
      c_warn "pages: $(cel_box_units_refusal "$unit.service")"
      return 1
    fi
    # No installed file yet: a live TRANSIENT unit of the same name would
    # shadow the new file until the manager restarts - stop it once.
    [ -f "$f" ] || systemctl --user stop "$unit.service" >/dev/null 2>&1 || true
    mkdir -p "$dir"; printf '%s\n' "$new" >"$f"; _PAGES_UNIT_CHANGED=1
    systemctl --user daemon-reload >/dev/null 2>&1 || true
  fi
  systemctl --user enable "$unit.service" >/dev/null 2>&1 || true
}

_pages_ensure() { # <public 0|1>
  local public="$1" port host log url tier moved="" wait="" pid
  # NOT ${public:+...}: "0" is a non-empty string, so that expansion fires on
  # the private tier too and would launch the public server against the
  # private port. Branch on the value.
  local -a flag=()
  if [ "$public" = 1 ]; then
    port="$(_pages_public_port)"; host=127.0.0.1
    log="$(_pages_log_dir)/pages-public.log"; tier=" (public)"; flag=(--public)
  else
    port="$(_pages_port)"; host="$(_pages_host)"
    log="$(_pages_log_dir)/pages.log"; tier=""
    [ -n "${CEL_PAGES_HOST:-}" ] || wait="$(_pages_wait_file "$port")"
  fi
  url="http://$host:$port/"
  if curl -sf -m 3 -o /dev/null "$url"; then
    c_ok "pages$tier already serving on $port"
    return 0
  fi
  # WAITING FOR THE TAILNET ADDRESS: a server started before tailscaled had
  # one (a boot) waits for it and answers nowhere meanwhile. That is not
  # down, and a second server beside it would race it for the port.
  if [ -n "$wait" ] && pid="$(tailnet_waiter "$wait")"; then
    c_ok "pages: waiting for the tailnet address before it listens on $port (pid $pid) - not starting a second one"
    return 0
  fi
  # ON LOOPBACK WHILE THE TAILNET ADDRESS IS THERE: a server that started
  # before tailscaled had an address (a boot) settled on 127.0.0.1, where no
  # other device reaches it. It is stopped and started again below, on the
  # address it would have chosen had there been one.
  if [ "$public" != 1 ] && [ -z "${CEL_PAGES_HOST:-}" ] && [ "$host" != 127.0.0.1 ] \
    && curl -sf -m 3 -o /dev/null "http://127.0.0.1:$port/"; then
    c_warn "pages: serving on 127.0.0.1:$port only - moving it to the tailnet address $host"
    _pages_stop 0
    moved=" on the tailnet address $host"
  fi
  mkdir -p "$(_pages_log_dir)"
  local unit=""
  if _pages_have_unit; then
    # An installed, enabled unit (like cel-dash), not a transient one: only
    # that comes back when the user manager restarts. A refused write starts
    # the box's own unit as it is, when there is one.
    unit="$(_pages_unit "$public")"
    _pages_unit_install "$unit" "$log" "${flag[@]}" \
      || [ -f "$(_pages_unit_dir)/$unit.service" ] || unit=""
  fi
  if [ -n "$unit" ]; then
    systemctl --user reset-failed "$unit.service" >/dev/null 2>&1 || true
    if [ "$_PAGES_UNIT_CHANGED" = 1 ]; then
      systemctl --user restart "$unit.service" >/dev/null 2>&1
    else
      systemctl --user start "$unit.service" >/dev/null 2>&1
    fi || c_warn "pages$tier: systemctl --user start $unit.service refused - see journalctl --user -u $unit"
  else
    # no user manager: setsid, so the server outlives the pane that ensured it
    setsid nohup "$CEL_ROOT/bin/cel" pages "${flag[@]}" >>"$log" 2>&1 &
  fi
  local i
  for i in 1 2 3 4 5 6 7 8; do
    sleep 0.5
    curl -sf -m 3 -o /dev/null "$url" && { c_ok "pages$tier started on $port$moved (log: $log)"; return 0; }
    if [ -n "$wait" ] && pid="$(tailnet_waiter "$wait")"; then
      c_ok "pages started (pid $pid), waiting for the tailnet address before it listens on $port (log: $log)"
      return 0
    fi
  done
  c_err "pages$tier did not come up on $port - see $log"
  return 1
}

# Fill in the workspace on documents published before attribution existed.
# Their sidecars already recorded the publishing cwd, so the answer is simply
# re-derivable - a migration, not a guess. Idempotent: anything already filled
# in, or whose cwd names no workspace, is left exactly as it is.
_pages_reindex() { # <root>
  local root="$1" f name ws cwd filled=0 skipped=0
  [ -d "$root/.meta" ] || { c_ok "nothing to reindex"; return 0; }
  for f in "$root"/.meta/*.json; do
    [ -f "$f" ] || continue
    name="$(basename "$f" .json)"
    case "$name" in revisions.log|feedback.log) continue;; esac
    ws="$(jq -r '.workspace // ""' "$f" 2>/dev/null || true)"
    [ -n "$ws" ] && continue
    cwd="$(jq -r '.cwd // ""' "$f" 2>/dev/null || true)"
    ws="$(_pages_workspace "$cwd")"
    if [ -z "$ws" ]; then skipped=$((skipped+1)); continue; fi
    local tmp; tmp="$(mktemp)"
    jq --arg w "$ws" '.workspace = $w' "$f" > "$tmp" && mv "$tmp" "$f"
    printf '  %-42s -> %s\n' "$name" "$ws"
    filled=$((filled+1))
  done
  c_ok "reindexed $filled document(s)$([ "$skipped" -gt 0 ] && printf ', %s left unfiled (cwd names no workspace)' "$skipped")"
}

# `--ensure` leaves a running server alone, so after an update the old code
# keeps serving. `--restart` stops the server for THIS TIER only - matched by
# the pages server.mjs path plus the port it was started on, so restarting the
# public tier never takes the private one down - then ensures as usual. A stop
# that finds nothing is not an error: the updater and the steward both call it.
_pages_stop() { # <public 0|1>
  local port pid env
  if [ "$1" = 1 ]; then port="$(_pages_public_port)"; else port="$(_pages_port)"; fi
  if _pages_have_unit; then systemctl --user stop "$(_pages_unit "$1").service" >/dev/null 2>&1 || true; fi
  for pid in $(pgrep -f 'tools/pages/server\.mjs' 2>/dev/null); do
    env="$(tr '\0' '\n' <"/proc/$pid/environ" 2>/dev/null | grep '^CEL_PAGES_PORT=' || true)"
    [ "$env" = "CEL_PAGES_PORT=$port" ] && { kill "$pid" 2>/dev/null && c_ok "stopped pages on $port (pid $pid)"; }
  done
  # and one still waiting for the tailnet address, which is no node server yet
  if [ "$1" != 1 ] && pid="$(tailnet_waiter "$(_pages_wait_file "$port")")"; then
    kill "$pid" 2>/dev/null && c_ok "stopped pages waiting for the tailnet address on $port (pid $pid)"
  fi
  return 0
}

_pages_restart() { # <public 0|1>
  _pages_stop "$1"
  _pages_ensure "$1"
}

cmd_pages() { # [--public] [--ensure] [--restart] [--reindex] [--port n] [--host h]
  local port="" host="" public=0 ensure=0 reindex=0 restart=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --public) public=1; shift ;;
      --ensure) ensure=1; shift ;;
      --restart) restart=1; shift ;;
      --reindex) reindex=1; shift ;;
      --port) port="$2"; shift 2 ;;
      --host) host="$2"; shift 2 ;;
      *) die "cel pages: unknown argument '$1' (want --public, --ensure, --restart, --reindex, --port, --host)" ;;
    esac
  done
  if [ "$reindex" -eq 1 ]; then
    _pages_reindex "$([ "$public" -eq 1 ] && _pages_public_root || _pages_root)"
    return $?
  fi
  have node || die "cel pages: node is not on PATH"
  [ "$restart" -eq 1 ] && { _pages_restart "$public"; return $?; }
  [ "$ensure" -eq 1 ] && { _pages_ensure "$public"; return $?; }
  local root
  if [ "$public" -eq 1 ]; then
    root="$(_pages_public_root)"
    # funnel/cloudflared proxy from localhost, so the public instance never
    # binds an interface itself
    port="${port:-$(_pages_public_port)}"; host="${host:-127.0.0.1}"
  else
    root="$(_pages_root)"
    port="${port:-$(_pages_port)}"
    # pinned (--host, CEL_PAGES_HOST), else the tailnet address - waited for
    # while tailscaled is still coming up after a boot - else loopback
    if [ -z "$host" ]; then
      if [ -n "${CEL_PAGES_HOST:-}" ]; then host="$CEL_PAGES_HOST"
      else host="$(tailnet_bind_host "cel pages" "$(_pages_wait_file "$port")")"; fi
    fi
  fi
  mkdir -p "$root"
  # feedback + promote controls exist ONLY on the private tier: the public
  # internet gets no path that prompts agents or changes what is published.
  # The private server carries the public root/URL so its promote button can
  # copy documents across.
  # CEL_PAGES_TRUSTED_ORIGINS optionally admits exact additional http(s)
  # origins on the private tier. The read-only public tier accepts tunnel
  # hosts without granting any control API. Mutations use X-Cel-CSRF from
  # GET /api/session, or a CEL_PAGES_CSRF_TOKEN supplied before server startup.
  CEL_PAGES_ROOT="$root" CEL_PAGES_PORT="$port" CEL_PAGES_HOST="$host" \
  CEL_PAGES_FEEDBACK="$([ "$public" -eq 1 ] && printf 0 || printf 1)" \
  CEL_PAGES_PUBLIC_ROOT="$(_pages_public_root)" \
  CEL_PAGES_PUBLIC_URL="$(_pages_public_url)" \
    exec node "$CEL_ROOT/tools/pages/server.mjs"
}

# `cel pages tunnel` - make the public tier reachable from the internet on a
# machine with no tailscale. Uses whichever tunnel binary is installed and
# prints a URL on stdout; cloudflared's quick tunnel needs no account at all.
# The URL is recorded so _pages_public_url (and therefore every share link)
# picks it up, and cleared when the tunnel dies.
cmd_pages_tunnel() { # [--provider cloudflared|ngrok] [--port n]
  local provider="" port=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --provider) provider="$2"; shift 2 ;;
      --port) port="$2"; shift 2 ;;
      *) die "cel pages tunnel: unknown argument '$1'" ;;
    esac
  done
  port="${port:-$(_pages_public_port)}"
  if [ -z "$provider" ]; then
    if have cloudflared; then provider=cloudflared
    elif have ngrok; then provider=ngrok
    else die "cel pages tunnel: install cloudflared (no account needed: https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/downloads/) or ngrok"; fi
  fi
  have "$provider" || die "cel pages tunnel: $provider is not on PATH"

  local urlf log; urlf="$(_pages_tunnel_url_file)"; log="$(_pages_log_dir)/pages-tunnel.log"
  mkdir -p "$(dirname "$urlf")" "$(_pages_log_dir)"
  : > "$log"
  case "$provider" in
    cloudflared) cloudflared tunnel --url "http://127.0.0.1:$port" --no-autoupdate >>"$log" 2>&1 & ;;
    ngrok)       ngrok http "$port" --log stdout >>"$log" 2>&1 & ;;
  esac
  local pid=$! i url=""
  for i in $(seq 1 40); do
    sleep 1
    url="$(grep -oE 'https://[a-z0-9-]+\.(trycloudflare\.com|ngrok[-.]free\.app|ngrok\.io)' "$log" | head -1)"
    [ -n "$url" ] && break
  done
  if [ -z "$url" ]; then
    kill "$pid" 2>/dev/null
    die "cel pages tunnel: $provider did not report a URL - see $log"
  fi
  printf '%s\n' "$url" > "$urlf"
  c_ok "public tier tunnelled: $url (provider $provider, pid $pid)" >&2
  c_warn "share links now use this host; it changes if the tunnel restarts" >&2
  printf '%s\n' "$url"
  # Foreground wait: the tunnel is the process, so it belongs in a pane the
  # same way the servers do. The URL file is cleared on exit so stale hosts
  # never end up in a share link.
  wait "$pid" || true
  rm -f "$urlf"
}

cmd_publish() { # [--public [--include page.html]...] <file> [name]
  local public=0
  local -a include=()
  [ "${1:-}" = "--public" ] && { public=1; shift; }
  while [ "${1:-}" = --include ]; do
    [ "$public" -eq 1 ] || die "cel publish: --include goes with --public"
    include+=("${2:-}"); shift 2
  done
  [ $# -ge 1 ] || die "cel publish: usage: cel publish [--public [--include page.html]...] <file> [name]"
  local file="$1" name="${2:-}"
  [ -f "$file" ] || die "cel publish: no such file: $file"
  local base ext
  base="$(basename "$file")"; ext="${base##*.}"
  [ "$ext" = "$base" ] && ext="html"   # no extension: it is a page
  if [ -z "$name" ]; then name="${base%.*}"; fi
  # names are URL segments and filenames at once - keep them boring
  name="$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]' | tr -cs 'a-z0-9._-' '-')"
  name="${name#-}"; name="${name%-}"
  name="${name%."$ext"}.$ext"
  [ "$name" != ".$ext" ] || die "cel publish: name '$2' sanitised to nothing"
  local root url ws; ws="$(_pages_workspace)"
  if [ "$public" -eq 1 ]; then
    # public shares live in an unguessable token dir with a manifest the
    # public server reads for expiry - same shape the nav bar creates.
    root="$(_pages_public_root)"
    local token ttl_h expires
    token="$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    ttl_h="${CEL_PAGES_SHARE_TTL_HOURS:-168}"
    if [ "$ttl_h" = "0" ]; then expires=null
    else expires="\"$(date -u -d "+$ttl_h hours" +%Y-%m-%dT%H:%M:%SZ)\""; fi
    mkdir -p "$root/$token"
    printf '{"doc":"%s","created":"%s","expires":%s}\n' \
      "$name" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$expires" > "$root/$token/.share.json"
    root="$root/$token"
    url="$(_pages_public_url)/$token/$name"
    # the page's own screenshots and styles (and any --include pages) go into
    # the share too, resolved next to the file being published
    if [ "$ext" = html ] || [ "$ext" = htm ]; then
      local srcdir; srcdir="$(cd "$(dirname "$file")" && pwd)"
      local planned
      if ! planned="$(node "$CEL_ROOT/tools/pages/bundle.mjs" plan "$srcdir" "$(basename "$file")" "${include[@]}")"; then
        rm -rf -- "$root"; die "cel publish: share not created"
      fi
      local a
      while IFS= read -r a; do [ -n "$a" ] && cp -- "$srcdir/$a" "$root/$a"; done < <(jq -r '.assets[]' <<<"$planned")
      jq -c --argjson p "$planned" '. + {assets: $p.assets}' "$root/.share.json" > "$root/.share.json.tmp" && mv "$root/.share.json.tmp" "$root/.share.json"
      [ "$(jq '.missing|length' <<<"$planned")" = 0 ] || c_warn "not found next to the page, so not shared: $(jq -r '.missing|join(", ")' <<<"$planned")" >&2
    fi
  else
    root="$(_pages_root)"
    # ONE FLAT NAMESPACE, BUT NOT A SHARED BLAST RADIUS. Republishing a name
    # in place keeps its URL stable across revisions, so names are never
    # timestamped. The clobber worth preventing is ANOTHER workspace's page of
    # the same name: only then is the name suffixed, with the publishing
    # workspace, so that workspace's own republishes stay stable too.
    local owner; owner="$(_pages_owner "$root" "$name")"
    if [ -n "$owner" ] && [ -n "$ws" ] && [ "$owner" != "$ws" ]; then
      # Separate statements: in a single `local a=... b=$a`, b reads an unset a
      # on this shell.
      local stem; stem="${name%."$ext"}"
      # SANITISE THE SUFFIX: it is appended after the document name was
      # sanitised, and a workspace called `team/docs` would otherwise produce
      # `report-team/docs.html`, a path. Same rule the document name gets.
      local wss; wss="$(printf '%s' "$ws" | tr '[:upper:]' '[:lower:]' | tr -cs 'a-z0-9._-' '-')"
      wss="${wss#-}"; wss="${wss%-}"; wss="${wss:-ws}"
      local want="$stem-$wss" n=1
      # The fallback must be free too: `report-beta.html` may already belong
      # to a third workspace. Walk until the name is unowned or ours.
      while :; do
        local cand="$want.$ext" cowner
        cowner="$(_pages_owner "$root" "$cand")"
        if [ -z "$cowner" ] || [ "$cowner" = "$ws" ]; then name="$cand"; break; fi
        n=$((n + 1)); want="$stem-$wss-$n"
      done
      c_warn "'$stem.$ext' belongs to workspace '$owner' - publishing as '$name' instead" >&2
    fi
    url="http://$(_pages_host):$(_pages_port)/$name"
  fi
  mkdir -p "$root/.meta"
  # EDIT HISTORY: republishing under the same name is the normal way to revise
  # a page, so the outgoing bytes are archived first - otherwise every revision
  # silently destroys the one a reader may still be looking at. Dot-prefixed,
  # so the server can never serve .versions as a document. Bounded at 20.
  if [ -f "$root/$name" ] && ! cmp -s "$file" "$root/$name"; then
    mkdir -p "$root/.versions/$name"
    cp "$root/$name" "$root/.versions/$name/$(date +%s).$ext"
    ls -1t "$root/.versions/$name" 2>/dev/null | tail -n +21 | while read -r old; do
      rm -f "$root/.versions/$name/$old"
    done
  fi
  cp "$file" "$root/$name"
  jq -nc --arg doc "$name" --arg pane "${HERDR_PANE_ID:-}" --arg ts "$(date -Is)" \
     --argjson bytes "$(wc -c < "$file" | tr -d ' ')" \
     '{ts: $ts, doc: $doc, pane: $pane, bytes: $bytes}' >> "$root/.meta/revisions.log"
  # Who published this is who gets its feedback: cel publish runs inside the
  # agent's own pane, so the herdr pane id is the routing address. The .meta
  # dir is unservable by construction (dotfile names 404).
  jq -n --arg pane "${HERDR_PANE_ID:-}" --arg cwd "$PWD" --arg ts "$(date -Is)" \
    --arg ws "$ws" \
    '{pane: $pane, cwd: $cwd, workspace: $ws, published: $ts}' > "$root/.meta/$name.json"
  printf '%s\n' "$url"
  # eval-proof second line for humans; the URL alone stays machine-readable
  c_ok "published as $name$([ "$public" -eq 1 ] && printf ' [PUBLIC - the whole internet]') (same name republish updates it)" >&2
}

# A LIVE share gets its page's assets without a new link (a re-share rotates
# the token and kills the URL people already have). Same token, created and
# expiry; the bundle is computed from the current private files and audited.
cmd_pages_bundle() { # <doc> [--include page.html]...
  local doc="${1:-}"; [ -n "$doc" ] || die "usage: cel pages bundle <doc> [--include page.html]..."
  shift
  local -a include=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --include) include+=("${2:-}"); shift 2 ;;
      *) die "cel pages bundle: unknown argument '$1' (want --include <page.html>)" ;;
    esac
  done
  have node || die "cel pages bundle: node is not on PATH"
  local out
  out="$(node "$CEL_ROOT/tools/pages/bundle.mjs" extend "$(_pages_root)" "$(_pages_public_root)" "$doc" "${include[@]}")" || exit 1
  local token; token="$(jq -r .token <<<"$out")"
  printf '%s\n' "$(_pages_public_url)/$token/$doc"
  c_ok "share of $doc now carries $(jq -r '.assets|length' <<<"$out") file(s): $(jq -r '.assets|join(", ")' <<<"$out") - same link, expires $(jq -r '.expires // "never"' <<<"$out")" >&2
  [ "$(jq '.missing|length' <<<"$out")" = 0 ] || c_warn "referenced but not published, so not shared: $(jq -r '.missing|join(", ")' <<<"$out")" >&2
}
