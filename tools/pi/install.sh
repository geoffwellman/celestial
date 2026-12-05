#!/usr/bin/env bash
# PI VERSIONS SIDE BY SIDE. pi loads parts of itself lazily (dist/bundle/
# chunks/*.js, named by content hash), so an npm upgrade in place - `pi update
# --self`, or `npm install -g` over the old tree - deletes files a running pi
# has yet to load, and it dies at its next lazy load ("Cannot find module
# .../chunks/anthropic-messages-<hash>.js"). So each version cel installs gets
# its own directory, and nothing a running process uses is ever replaced:
#
#   <store>/<version>/         an npm --prefix install of that version, renamed
#                              into place only once complete
#   <store>/current            -> <version>, switched by one rename
#   ~/.local/bin/pi            a launcher: resolves `current` once, exports
#                              CEL_PI_TREE=<store>/<version> and execs that
#                              version's pi. node resolves the real path, so a
#                              running pi keeps its own tree whatever `current`
#                              says later.
#
# A version that is no longer current is removed only when no process uses it
# (/proc: exe, cwd, open files, mappings, or CEL_PI_TREE naming it - pi sets
# its title to `pi`, so its argv no longer says which tree it runs). A copy
# npm installed under a mise node before this (the legacy global) loses its bin
# link at once, so new launches reach the launcher, and its files go only once
# no pi launched without CEL_PI_TREE is left. Nothing is ever restarted.
#
#   install.sh install <version|latest>   install, switch, collect
#   install.sh gc                         collect only
#   install.sh current                    the version `pi` launches
#   install.sh cli                        the real path of that version's cli
set -euo pipefail

PKG='@earendil-works/pi-coding-agent'
STORE="${XDG_DATA_HOME:-$HOME/.local/share}/cel/tools/pi"
LAUNCHER="$HOME/.local/bin/pi"
MARK='# cel pi launcher'
MISE_DATA="${MISE_DATA_DIR:-$HOME/.local/share/mise}"
# A tree that stopped being what launches reach this long ago or less is kept
# whatever /proc says: a launcher that resolved it just before the switch, or
# a shim that found the legacy copy just before its link went, may not have
# exec'd yet, and a process that has not started carries no marker.
GRACE="${CEL_PI_RETIRE_GRACE:-60}"
[[ "$GRACE" =~ ^[0-9]+$ ]] || GRACE=60
# This process and what it starts are no session: a marker inherited from the
# pi this ran under stays on that pi, which keeps its tree anyway.
unset CEL_PI_TREE

say() { printf '  %s\n' "$*"; }
die() { printf 'pi install: %s\n' "$*" >&2; exit 1; }

_complete() { # <dir> <version>
  [ -f "$1/.cel-complete" ] && [ -x "$1/bin/pi" ] \
    && [ "$(jq -r '.version // empty' "$1/lib/node_modules/$PKG/package.json" 2>/dev/null)" = "$2" ]
}

# One pid using <dir>, or nothing. Every check is one process over all of
# /proc; another user's process cannot be read and is not counted. /proc
# names real paths (and the launcher exports CEL_PI_TREE as one), so <dir> is
# compared as its real path: a store reached through a symlink is the same
# store.
_holder() { # <dir>
  local d hit
  d="$(readlink -f -- "$1")" || return 1
  hit="$(find /proc/[0-9]*/exe /proc/[0-9]*/cwd /proc/[0-9]*/fd -maxdepth 1 \
    \( -lname "$d" -o -lname "$d/*" \) -print 2>/dev/null | grep -v "^/proc/$$/" | head -1)" || true
  [ -z "$hit" ] || { hit="${hit#/proc/}"; printf '%s' "${hit%%/*}"; return 0; }
  hit="$( { grep -lsF -- "$d/" /proc/[0-9]*/maps 2>/dev/null || true; } | grep -v "^/proc/$$/" | head -1)"
  [ -z "$hit" ] || { hit="${hit#/proc/}"; printf '%s' "${hit%%/*}"; return 0; }
  hit="$( { grep -lsxzF -- "CEL_PI_TREE=$d" /proc/[0-9]*/environ 2>/dev/null || true; } | grep -v "^/proc/$$/" | head -1)"
  [ -z "$hit" ] || { hit="${hit#/proc/}"; printf '%s' "${hit%%/*}"; return 0; }
  return 1
}

# A pi started without the launcher (no CEL_PI_TREE) on a mise node, which
# is how the legacy global's shim ran it: which legacy tree it loads cannot be
# told, so it keeps every legacy tree. It is a pi by its name once pi has
# renamed itself, and before that by its command line (`node <...>/pi` or a
# path into the package). Read with builtins: a grep for the package name
# would find its own command line.
_unmarked_pi() {
  local mise e p x comm hit
  local -a env argv
  mise="$(readlink -f -- "$MISE_DATA")" || return 1
  for e in $(find /proc/[0-9]*/exe -maxdepth 0 -lname "$mise/installs/*" 2>/dev/null); do
    p="${e%/exe}"
    [ "${p#/proc/}" != "$$" ] || continue
    mapfile -d '' env 2>/dev/null < "$p/environ" || continue
    hit=1
    for x in ${env[@]+"${env[@]}"}; do case "$x" in CEL_PI_TREE=*) hit=0; break ;; esac; done
    [ "$hit" = 1 ] || continue
    comm=""; { read -r comm < "$p/comm"; } 2>/dev/null || continue
    hit=0
    [ "$comm" != pi ] || hit=1
    mapfile -d '' argv 2>/dev/null < "$p/cmdline" || continue
    for x in ${argv[@]+"${argv[@]:1:2}"}; do
      case "$x" in */pi|*"/node_modules/$PKG/"*) hit=1 ;; esac
    done
    [ "$hit" = 0 ] || { printf '%s' "${p#/proc/}"; return 0; }
  done
  return 1
}

# Was <tree> what launches reached within the grace? Its `.cel-retired`
# stamp is the moment it stopped being.
_recent() { # <tree>
  local s
  [ -f "$1/.cel-retired" ] || return 1
  s="$(stat -c %Y -- "$1/.cel-retired" 2>/dev/null)" || return 1
  [ $(( $(date +%s) - s )) -lt "$GRACE" ]
}

# Each real mise node release (aliases such as `lts` are links, skipped).
_nodes() {
  local d
  for d in "$MISE_DATA"/installs/node/*/; do
    d="${d%/}"; [ -d "$d" ] && [ ! -L "$d" ] && printf '%s\n' "$d"
  done
  return 0
}

# New launches must reach the launcher: npm's bin link for pi under any mise
# node goes (only the link - the tree stays until _collect), and so does
# mise's shim once no node holds a pi.
_retire_legacy_links() {
  local d l removed=0
  while IFS= read -r d; do
    l="$d/bin/pi"
    [ -L "$l" ] || continue
    case "$(readlink "$l")" in *"lib/node_modules/$PKG/"*) ;; *) continue ;; esac
    : > "$d/lib/node_modules/$PKG/.cel-retired" 2>/dev/null || true
    rm -f -- "$l"; removed=1
    say "pi: launches no longer reach the copy under node ${d##*/} (its files stay until nothing runs it)"
  done < <(_nodes)
  [ "$removed" = 1 ] || [ -e "$MISE_DATA/shims/pi" ] || [ -L "$MISE_DATA/shims/pi" ] || return 0
  ! command -v mise >/dev/null 2>&1 || mise reshim >/dev/null 2>&1 || true
  local any=0
  while IFS= read -r d; do [ -e "$d/bin/pi" ] && any=1; done < <(_nodes)
  [ "$any" = 1 ] || rm -f -- "$MISE_DATA/shims/pi"
}

_collect() {
  local cur d v pid legacy=0
  cur="$(readlink "$STORE/current" 2>/dev/null || true)"
  for d in "$STORE"/.tmp.*; do
    [ -e "$d" ] || continue
    rm -rf -- "$d"   # an install that never finished; never anyone's tree
  done
  for d in "$STORE"/*/; do
    d="${d%/}"; v="${d##*/}"
    [ -d "$d" ] && [ ! -L "$d" ] && [ "$v" != "$cur" ] || continue
    if _recent "$d"; then
      say "pi $v kept: launches reached it less than ${GRACE}s ago"
    elif pid="$(_holder "$d")"; then
      say "pi $v kept: in use (pid $pid)"
    else
      rm -rf -- "$d"; say "pi $v removed (nothing runs it)"
    fi
  done
  while IFS= read -r d; do
    [ -d "$d/lib/node_modules/$PKG" ] && [ ! -e "$d/bin/pi" ] || continue
    if _recent "$d/lib/node_modules/$PKG"; then
      say "pi under node ${d##*/} kept: launches reached it less than ${GRACE}s ago"
    elif pid="$(_holder "$d/lib/node_modules/$PKG")" || pid="$(_unmarked_pi)"; then
      say "pi under node ${d##*/} kept: pid $pid may run it"
    else
      rm -rf -- "$d/lib/node_modules/$PKG"; say "pi under node ${d##*/} removed (nothing runs it)"
    fi
  done < <(_nodes)
}

_write_launcher() {
  local tmp
  tmp="$(mktemp "$LAUNCHER.XXXXXX")"
  cat > "$tmp" <<SH
#!/bin/sh
$MARK (written by cel's tools/pi/install.sh; cel setup and cel update rewrite it)
# Runs the version $STORE/current names, with CEL_PI_TREE naming its tree,
# so cel removes a version only once nothing runs it.
d=\$(readlink -f '$STORE/current') && [ -x "\$d/bin/pi" ] \\
  || { echo "pi: no version installed in $STORE - run: cel setup --agents pi" >&2; exit 127; }
if [ "\${1:-}" = update ]; then
  self=yes; skip=1
  for a; do
    [ "\$skip" = 1 ] && { skip=0; continue; }
    case "\$a" in
      --self|--all|--force|self|pi) self=yes; break ;;
      --extensions|--models|--extension) self=no ;;
      -*) ;;
      *) self=no ;;
    esac
  done
  if [ "\$self" = yes ]; then
    echo "pi: not updated here - cel installs each pi version beside the last, so running sessions keep theirs; an update in place would delete files they still load. Run: cel update" >&2
    exit 2
  fi
fi
CEL_PI_TREE=\$d
export CEL_PI_TREE
exec "\$d/bin/pi" "\$@"
SH
  chmod 755 "$tmp"
  if [ -f "$LAUNCHER" ] && cmp -s "$tmp" "$LAUNCHER"; then rm -f "$tmp"; return 0; fi
  mv -f "$tmp" "$LAUNCHER"
}

_install() { # <version|latest>
  local want="$1" dir tmp got was
  if [ "$want" = latest ]; then
    want="$(npm view "$PKG" version)" || die "npm view $PKG version failed"
  fi
  [[ "$want" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "not a version: '$want'"
  mkdir -p "$(dirname "$LAUNCHER")"
  if [ -e "$LAUNCHER" ] && ! grep -qF "$MARK" "$LAUNCHER" 2>/dev/null; then
    die "$LAUNCHER is not cel's pi launcher - move it aside, then rerun"
  fi
  dir="$STORE/$want"
  if ! _complete "$dir" "$want"; then
    tmp="$(mktemp -d "$STORE/.tmp.XXXXXX")"
    npm install -g --prefix "$tmp" --no-fund --no-audit --ignore-scripts "$PKG@$want" >&2 \
      || { rm -rf -- "$tmp"; die "npm install of $PKG@$want failed"; }
    got="$(jq -r '.version // empty' "$tmp/lib/node_modules/$PKG/package.json" 2>/dev/null || true)"
    [ "$got" = "$want" ] && [ -x "$tmp/bin/pi" ] || { rm -rf -- "$tmp"; die "npm left $PKG ${got:-nothing}, not $want"; }
    : > "$tmp/.cel-complete"
    # never current, so never anyone's tree: an unfinished one is replaced
    rm -rf -- "$dir"
    mv -T "$tmp" "$dir"
  fi
  was="$(readlink "$STORE/current" 2>/dev/null || true)"
  ln -sfn "$want" "$STORE/.current.$$"
  mv -T "$STORE/.current.$$" "$STORE/current"
  # the moment launches stopped reaching it, for the collection's grace
  [ -z "$was" ] || [ "$was" = "$want" ] || [ ! -d "$STORE/$was" ] || : > "$STORE/$was/.cel-retired"
  rm -f -- "$dir/.cel-retired"
  _write_launcher
  _retire_legacy_links
  say "pi $want is what pi launches ($dir)"
}

cmd="${1:-}"
case "$cmd" in
  install|gc)
    mkdir -p "$STORE"
    exec 9>"$STORE/.lock"
    flock -x 9
    if [ "$cmd" = install ]; then
      [ $# -eq 2 ] || die "usage: install.sh install <version|latest>"
      _install "$2"
    fi
    _collect ;;
  current) v="$(readlink "$STORE/current")" || die "no pi installed in $STORE"; printf '%s\n' "$v" ;;
  cli) readlink -f "$STORE/current/bin/pi" || die "no pi installed in $STORE" ;;
  *) die "usage: install.sh install <version|latest> | gc | current | cli" ;;
esac
