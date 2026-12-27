# shellcheck shell=bash
# Setup installs trusted code. Tests must replace every network/process boundary;
# never call setup against the user's actual HOME or running services.
[ -n "${_CEL_INSTALL:-}" ] && return 0
_CEL_INSTALL=1
# shellcheck source=lib/manifest.sh
. "${BASH_SOURCE[0]%/*}/manifest.sh"
# shellcheck source=lib/externals.sh
. "${BASH_SOURCE[0]%/*}/externals.sh"
# shellcheck source=lib/version.sh
. "${BASH_SOURCE[0]%/*}/version.sh"
# shellcheck source=lib/gateway.sh
. "${BASH_SOURCE[0]%/*}/gateway.sh"   # gateway_omp_dir, gateway_pi_dir
# shellcheck source=lib/boxguard.sh
. "${BASH_SOURCE[0]%/*}/boxguard.sh"   # the free-space floor and build room; the build slot

# Verify a complete download before anything can execute it. A failing curl must
# not be hidden by a successful shell on the other side of a pipeline.
install_download() {
  local url="$1" digest="$2" destination="$3" actual
  [[ "$url" == https://* && "$digest" =~ ^[a-f0-9]{64}$ ]] || {
    echo "invalid pinned download URL or SHA-256" >&2; return 1;
  }
  curl -fSL "$url" -o "$destination" || return
  actual="$(sha256sum "$destination")" || return
  [ "${actual%% *}" = "$digest" ] || {
    echo "checksum mismatch: $url" >&2; return 1;
  }
}

# Each manifest asset is either one binary or one named tar.gz member. Extract
# only that member to stdout, never paths supplied by the archive onto disk.
install_pinned_binary() (
  set -euo pipefail
  local section="$1" name="$2" bin="${3:-$2}" directory="${4:-$HOME/.local/bin}" arch asset url digest member tmp stage
  arch="$(uname -m)" || exit
  case "$arch" in x86_64|amd64) arch=x64;; aarch64|arm64) arch=arm64;;
    *) echo "no pinned $name release for architecture: $arch" >&2; exit 1;; esac
  asset="$(yq -er --arg s "$section" --arg n "$name" --arg a "$arch" \
    '.[$s][$n].assets[$a]' "$CEL_MANIFEST")" || exit
  url="$(jq -er '.url' <<<"$asset")" || exit
  digest="$(jq -er '.sha256' <<<"$asset")" || exit
  member="$(jq -r '.member // ""' <<<"$asset")" || exit
  tmp="$(mktemp -d)" || exit
  trap 'rm -rf "$tmp"; [ -z "${stage:-}" ] || rm -f "$stage"' EXIT
  install_download "$url" "$digest" "$tmp/download" || exit
  if [ -n "$member" ]; then
    tar -xOzf "$tmp/download" -- "$member" > "$tmp/binary" || exit
  else
    mv "$tmp/download" "$tmp/binary" || exit
  fi
  [ -s "$tmp/binary" ] || exit 1
  mkdir -p "$directory" || exit
  stage="$(mktemp "$directory/.cel-install.XXXXXX")" || exit
  cat "$tmp/binary" > "$stage" || exit
  chmod 755 "$stage" || exit
  mv -fT "$stage" "$directory/$bin"
)

install_script() (
  set -euo pipefail
  local url="$1" digest="$2" shell="$3" tmp
  shift 3
  tmp="$(mktemp -d)" || exit
  trap 'rm -rf "$tmp"' EXIT
  install_download "$url" "$digest" "$tmp/install" || exit
  "$shell" "$tmp/install" "$@"
)

# Manifest commands are trusted repository policy, not workspace input. Every
# command runs with errexit AND pipefail, even when setup is called in an if.
install_command() {
  local label="$1" command="$2" version="${3:-}"
  echo "    installing $label${version:+ ($version)}"
  export -f install_download install_pinned_binary install_script
  if CEL_MANIFEST="$CEL_MANIFEST" CEL_INSTALL_VERSION="$version" \
      bash -e -u -o pipefail -c "$command"; then
    return 0
  else
    local status=$?
    c_err "$label installation failed (exit $status)"
    return "$status"
  fi
}

# gh 3.0 is newer than 2.90; concatenating their digits gets that backwards.
install_gh_supported() {
  local version
  version="$(gh --version)" || return
  [[ "$version" =~ ^gh[[:space:]]version[[:space:]]([0-9]+)\.([0-9]+)\. ]] || return 1
  (( 10#${BASH_REMATCH[1]} > 2 || (10#${BASH_REMATCH[1]} == 2 && 10#${BASH_REMATCH[2]} >= 90) ))
}

# Is the installed <base tool> new enough to keep? Only these have a floor.
install_base_supported() {
  case "$1" in
    gh) install_gh_supported ;;
    jq) ! jq_trouble >/dev/null ;;
  esac
}

install_base() {
  c_hd "Base tools"
  export PATH="$HOME/.local/bin:$HOME/.local/share/mise/shims:$PATH"
  # Distribution prerequisites deliberately follow the operator's apt sources;
  # this is a pinned application bootstrap, not a reproducible OS image.
  local b package
  # x86_64-linux-musl-gcc: the C compiler the musl release build needs for
  # the C in its crates (the SQLite store's); musl-tools brings it.
  # column prints cel's own tables (settings, subagents): without it they are empty.
  for b in git jq curl tar gzip column cc x86_64-linux-musl-gcc; do
    if ! have "$b"; then
      have apt-get || { c_err "install $b with your distribution's package manager, then retry"; return 1; }
      case "$b" in
        cc) package=build-essential ;;
        column) package=bsdextrautils ;;
        x86_64-linux-musl-gcc) package=musl-tools ;;
        *) package="$b" ;;
      esac
      sudo apt-get install -y "$package" || return
    fi
  done
  if ! yq_ok; then
    if ! have pipx; then
      have apt-get || { c_err "install pipx and Python yq 4.1.2, then retry"; return 1; }
      sudo apt-get install -y pipx || return
    fi
    pipx install --force 'yq==4.1.2' || return
    yq_ok || { c_err "Python yq is still missing or shadowed on PATH"; return 1; }
  fi
  [ ! -f "$HOME/.cargo/env" ] || . "$HOME/.cargo/env"
  local names cmd version
  names="$(yq -r '.base_tools | keys_unsorted[]' "$CEL_MANIFEST")" || return
  for b in $names; do
    if have "$b" && install_base_supported "$b"; then
      c_ok "$b already installed (retained)"
      continue
    fi
    cmd="$(yq -er --arg b "$b" '.base_tools[$b].install' "$CEL_MANIFEST")" || return
    version="$(yq -er --arg b "$b" '.base_tools[$b].version' "$CEL_MANIFEST")" || return
    # The distribution's own can be older than cel's filters run on (Debian 12
    # has 1.6): it stays where it is, and the pinned one goes before it, in
    # /usr/local/bin - a system directory, since cel pr takes no other jq.
    [ "$b" != jq ] || c_warn "$(jq_trouble). Putting jq $version in /usr/local/bin"
    install_command "$b" "$cmd" "$version" || return
    hash -r
    [ "$b" != jq ] || ! jq_trouble >/dev/null \
      || { c_err "$(jq_trouble), and it still comes before the $version now in /usr/local/bin: take it away, then retry"; return 1; }
    [ ! -f "$HOME/.cargo/env" ] || . "$HOME/.cargo/env"
    have "$b" || { c_err "$b still missing after installation"; return 1; }
  done
}

# NPM GLOBALS LIVE UNDER ONE NODE. What a node that is no longer active
# still holds - the release the box last ran - read from mise's node
# installs (each real release directory once; aliases such as `lts` are
# symlinks and skipped). Nothing is printed when no node holds it.
_mise_node_installs() { # -> one real node release directory per line
  local d
  for d in "${MISE_DATA_DIR:-$HOME/.local/share/mise}"/installs/node/*/; do
    d="${d%/}"
    [ -d "$d" ] && [ ! -L "$d" ] && printf '%s\n' "$d"
  done
}
npm_stranded() { # <npm package> -> "<version>\t<node release>" of the newest release any node holds
  local d v best="" node=""
  while IFS= read -r d; do
    v="$(jq -r '.version // empty' "$d/lib/node_modules/$1/package.json" 2>/dev/null)" || continue
    [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
    if [ -z "$best" ] || cel_version_lt "$best" "$v"; then best="$v"; node="${d##*/}"; fi
  done < <(_mise_node_installs)
  [ -z "$best" ] || printf '%s\t%s\n' "$best" "$node"
}
# Which npm package put <bin> into a node's bin directory, from that link.
npm_bin_owner() { # <bin> -> "<package>\t<version>\t<node release>" (newest), or nothing
  local d link pkg v best="" out=""
  while IFS= read -r d; do
    link="$(readlink "$d/bin/$1" 2>/dev/null)" || continue
    [[ "$link" =~ lib/node_modules/((@[^/]+/)?[^/@]+)/ ]] || continue
    pkg="${BASH_REMATCH[1]}"
    v="$(jq -r '.version // empty' "$d/lib/node_modules/$pkg/package.json" 2>/dev/null)" || continue
    [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
    if [ -z "$best" ] || cel_version_lt "$best" "$v"; then best="$v"; out="$pkg"$'\t'"$v"$'\t'"${d##*/}"; fi
  done < <(_mise_node_installs)
  [ -z "$out" ] || printf '%s\n' "$out"
}

# The release a (re)install writes: the pin, or - for an npm agent - the
# newer release a node that is no longer active still holds, so a node switch
# puts back what the box ran instead of downgrading it to the pin.
_install_agent_version() { # <agent>
  local pin pkg old
  pin="$(agent_get "$1" version)" || return
  pkg="$(agent_get "$1" npm_package)" || return
  if [ -n "$pkg" ] && old="$(npm_stranded "$pkg")" && [ -n "$old" ] && cel_version_lt "$pin" "${old%%$'\t'*}"; then
    pin="${old%%$'\t'*}"
  fi
  printf '%s' "$pin"
}

# An agent whose bin is a dead mise shim is reinstalled with its own
# installer under the active node; a working bin is never touched. Asked, and
# reinstalled, in the global mise context (shim_global_dir), so the answer
# and the node `npm install -g` writes into do not depend on the directory
# setup or update was run from. A check that timed out (shim_dead 2) is
# warned about and left alone: a hung mise never triggers a reinstall. 0 when
# the bin is not a dead shim (or no longer is); 1 with the reason and the
# fix; 2 when it cannot be told (warned; the caller leaves the agent alone).
install_agent_revive() { # <agent>
  local a="$1" bin cmd version why g sd=0
  g="$(shim_global_dir)"
  bin="$(agent_get "$a" bin)" || return
  shim_dead "$bin" "$g" || sd=$?
  case "$sd" in
    1) return 0 ;;
    2) c_warn "$a: could not tell whether $bin runs ($SHIM_ERR) - left as it is"; return 2 ;;
  esac
  why="$SHIM_ERR"
  cmd="$(agent_get "$a" install)" || return
  [ -n "$cmd" ] || { c_err "$a: $bin is a dead mise shim ($why) and $a declares no installer"; return 1; }
  version="$(_install_agent_version "$a")" || return
  c_warn "$a: $bin is a dead mise shim ($why) - reinstalling $version under the active node"
  ( cd "$g" && install_command "$a" "$cmd" "$version" ) \
    || { c_err "$a: reinstalling $version failed - fix the cause above, then run: cel setup --agents $a"; return 1; }
  ! have mise || ( cd "$g" && mise reshim ) >/dev/null 2>&1 || true
  sd=0
  have "$bin" && { shim_dead "$bin" "$g" || sd=$?; }
  case "$sd" in
    1) c_ok "$a reinstalled ($version) under the active node" ;;
    2) c_warn "$a reinstalled ($version); could not tell whether $bin runs now ($SHIM_ERR)" ;;
    *) c_err "$a: $bin still does not run after reinstalling ${SHIM_ERR:+($SHIM_ERR) }- run: cel setup --agents $a"
       return 1 ;;
  esac
}

# A pi that is not cel's launcher - npm put it under a mise node, as cel did
# before tools/pi/install.sh - is moved to the launcher at the version it
# runs now: the same pi, in a directory of its own, so the next upgrade
# replaces nothing a running session loads. Running sessions keep the copy
# they started from; it goes once none runs it.
install_pi_launcher() {
  local v
  ! grep -qF '# cel pi launcher' "$HOME/.local/bin/pi" 2>/dev/null || return 0
  v="$( (cd "$(shim_global_dir)" && pi --version) 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)"
  [ -n "$v" ] || v="$(agent_get pi version)" || return
  "$CEL_ROOT/tools/pi/install.sh" install "$v" \
    || { c_err "pi: could not install $v beside the running copy - fix the cause above, then run: cel setup --agents pi"; return 1; }
  c_ok "pi $v now runs through ~/.local/bin/pi, one directory per version; running sessions keep theirs"
}

install_agents() {
  local want="${1:-}" names a required bin cmd version
  c_hd "Agents"
  names="$(agent_names)" || return
  for a in $names; do
    required="$(agent_get "$a" required)" || return
    if [ -n "$want" ] && [ "$want" != all ] && [[ ",$want," != *",$a,"* ]] && [ "$required" != true ]; then
      continue
    fi
    bin="$(agent_get "$a" bin)" || return
    cmd="$(agent_get "$a" install)" || return
    version="$(agent_get "$a" version)" || return
    if have "$bin"; then
      local sd=0
      shim_dead "$bin" "$(shim_global_dir)" || sd=$?
      case "$sd" in
        1) c_ok "$a already installed (retained; setup does not enforce its version)"
           # an agent installed side by side (pi) that is not on its launcher yet
           case "$cmd" in *'/tools/pi/install.sh"'*) install_pi_launcher || return 1 ;; esac ;;
        2) c_warn "$a: could not tell whether $bin runs ($SHIM_ERR) - retained" ;;
        *) install_agent_revive "$a" || [ "$?" = 2 ] || return 1 ;;
      esac
    else
      install_command "$a" "$cmd" "$version" || return
      have "$bin" || { c_err "$a still missing after installation"; return 1; }
      c_ok "$a installed ($version)"
    fi
    install_extensions "$a" || return
  done
}

install_extensions() {
  local a="$1" f ext
  f="$(agent_get "$a" extensions_file)" || return
  [ -z "$f" ] || [ ! -f "$CEL_ROOT/$f" ] && return 0
  have "$(agent_get "$a" bin)" || return 0
  echo "    $a extensions:"
  while read -r ext; do
    case "$ext" in ''|\#*) continue;; esac
    if [ "$a" = pi ]; then
      # THROUGH pi's OWN INSTALLER, not npm. `npm install -g` puts the package
      # on disk and nothing more; pi loads only what `pi install <source>` has
      # registered in its settings (including the Anthropic auth extension,
      # the only way pi reaches a Claude subscription). `npm:` is pi's source
      # scheme; the version pin rides along.
      "$(agent_get "$a" bin)" install "npm:$ext" || return
      echo "      + $ext"
    fi
  done < "$CEL_ROOT/$f"
}

# The declared package names, version stripped, for anything that wants to
# compare against `pi list`.
extension_names() { # <agent>
  local f; f="$(agent_get "$1" extensions_file)" || return
  [ -n "$f" ] && [ -f "$CEL_ROOT/$f" ] || return 0
  grep -vE '^\s*(#|$)' "$CEL_ROOT/$f" | sed -E 's/^(@?[^@]+)@.*$/\1/'
}

# Which declared extensions pi does NOT have loaded. Empty when all present, or
# when pi is absent (nothing to check).
extensions_missing() { # <agent>
  local a="$1" have_list n
  local bin; bin="$(agent_get "$a" bin)"
  have "$bin" || return 0
  [ "$a" = pi ] || return 0
  have_list="$("$bin" list 2>/dev/null || true)"
  while read -r n; do
    [ -n "$n" ] || continue
    printf '%s\n' "$have_list" | grep -qF -- "$n" || printf '%s\n' "$n"
  done < <(extension_names "$a")
}

# Generate to a temporary file so failure retains an existing usable skill.
generate_skills() {
  local names n cmd req tmp
  names="$(generated_skill_names)" || return
  [ -z "$names" ] && return 0
  c_hd "Generated skills"
  for n in $names; do
    cmd="$(generated_skill_get "$n" command)" || return
    req="$(generated_skill_get "$n" requires)" || return
    if [ -n "$req" ] && ! have "$req"; then c_warn "$n skipped ($req not installed)"; continue; fi
    mkdir -p "$CEL_ROOT/core/skills/$n" || return
    tmp="$(mktemp "$CEL_ROOT/core/skills/$n/.generated.XXXXXX")" || return
    if bash -e -u -o pipefail -c "$cmd" > "$tmp" && [ -s "$tmp" ]; then
      mv "$tmp" "$CEL_ROOT/core/skills/$n/SKILL.md" || return
      c_ok "$n (from: $cmd)"
    else
      rm -f "$tmp"; c_err "$n generation failed"; return 1
    fi
  done
}

herdr_integrations() {
  have herdr || return 0
  c_hd "herdr integrations"
  local names a hi bin
  names="$(agent_names)" || return
  for a in $names; do
    hi="$(agent_get "$a" herdr_integration)" || return
    bin="$(agent_get "$a" bin)" || return
    [ -z "$hi" ] && continue
    have "$bin" || continue
    herdr integration install "$hi" || { c_err "$hi integration failed"; return 1; }
    c_ok "$hi"
  done
}

install_externals() {
  local base="$CEL_ROOT/externals.yaml" rows kind name ref source origin market dir repo subpath tmp installed previous old
  [ -f "$base" ] || return 0
  rows="$(externals_resolved "$base" "$@")" || {
    c_err "invalid or conflicting externals - resolve before installing"; return 1;
  }
  [ -n "$rows" ] || return 0
  c_hd "Externals"
  while IFS=$'\t' read -r kind name ref source origin; do
    case "$kind" in
      herdr_plugin)
        have herdr || { c_err "$name requires herdr"; return 1; }
        herdr plugin install "$source" --ref "$ref" --yes || return
        c_ok "herdr/$name ($ref)"
        ;;
      plugin)
        have claude || { c_err "$name requires claude"; return 1; }
        # Plugin versions are cache keys: a changed SHA with the same upstream
        # version can make `plugin update` silently retain old bytes. Include
        # the full pin in the marketplace identity to give it a fresh cache.
        market="celestial-$name-$ref"
        installed="$(claude plugin list --json)" || return
        previous="$(jq -r --arg name "$name" --arg current "$name@$market" '
          if type != "array" then error("invalid Claude plugin list") else
            .[] | select(.scope == "user" and .id != $current) | .id |
            select(test("^"+$name+"@celestial-"+$name+"-[a-f0-9]{40}$"))
          end' <<< "$installed")" || return
        dir="${XDG_DATA_HOME:-$HOME/.local/share}/celestial/marketplaces/$market"
        mkdir -p "$dir/.claude-plugin" || return
        subpath="${source#*/}"
        repo="${source%%/*}/${subpath%%/*}"
        if [[ "$subpath" == */* ]]; then subpath="${subpath#*/}"; else subpath=""; fi
        tmp="$(mktemp "$dir/.claude-plugin/.marketplace.XXXXXX")" || return
        if ! jq -n --arg market "$market" --arg name "$name" --arg repo "$repo" --arg sha "$ref" --arg path "$subpath" '
          {name:$market,owner:{name:"Celestial"},plugins:[{name:$name,
            source:(if $path == "" then {source:"github",repo:$repo,sha:$sha}
              else {source:"git-subdir",url:("https://github.com/"+$repo+".git"),path:$path,sha:$sha} end)}]}' > "$tmp"; then
          rm -f "$tmp"; return 1
        fi
        mv "$tmp" "$dir/.claude-plugin/marketplace.json" || return
        claude plugin marketplace add "$dir" --scope user || return
        claude plugin install --yes --scope user "$name@$market" || return
        # Retire only this installer's previous user-scope pins after success.
        # Claude retains orphaned cache bytes for sessions still using them.
        while IFS= read -r old; do
          [ -n "$old" ] || continue
          claude plugin uninstall "$old" --scope user || return
          claude plugin marketplace remove "${old#*@}" || return
        done <<< "$previous"
        c_ok "claude/$name ($ref)"
        ;;
    esac
  done <<< "$rows"
}

# GLOBAL NPM TOOLS (externals.yaml `npm_tools`, the base file only): a tool
# installed into the global npm of the box's node that registers itself with
# the runtimes. The registry tarball is downloaded and its sha512 checked
# against the recorded `integrity` (npm's dist.integrity) before npm sees it;
# npm installs that local file, and the package's own npm-shrinkwrap.json
# pins its dependencies. A release at or above the pin is kept, never
# downgraded. `register` is the tool's own `doctor`/`setup` CLI (REA's): its
# doctor runs first and setup only when the box is not aligned. The skill
# the tool installs is its own, never a copy in core/skills.
_npm_tools_rows() { # -> name package version integrity bin profile clients (tab separated)
  local f="$CEL_ROOT/externals.yaml"
  [ -f "$f" ] || return 0
  yq -r '(.npm_tools // {}) | to_entries[] | .key as $k | .value as $v |
    if ($k | test("^[a-z0-9][a-z0-9-]*$")) and ($v | type == "object")
      and ($v.package | type == "string") and ($v.package | test("^(@[a-z0-9][a-z0-9._-]*/)?[a-z0-9][a-z0-9._-]*$"))
      and ($v.version | type == "string") and ($v.version | test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))
      and ($v.integrity | type == "string") and ($v.integrity | test("^sha512-[A-Za-z0-9+/]{86}==$"))
      and ($v.bin | type == "string") and ($v.bin | test("^[a-z0-9][a-z0-9-]*$"))
      and ($v.source | type == "string") and ($v.source | test("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"))
      and ($v.license == "MIT" or $v.license == "Apache-2.0")
      and ($v.register | type == "object")
      and ($v.register.tool_catalog_profile | type == "string") and ($v.register.tool_catalog_profile | test("^[a-z][a-z-]*$"))
      and ($v.register.clients | type == "array") and ($v.register.clients | length > 0)
      and all($v.register.clients[]; type == "string" and test("^[a-z][a-z_]*$"))
    then [$k, $v.package, $v.version, $v.integrity, $v.bin, $v.register.tool_catalog_profile, ($v.register.clients | join(" "))] | @tsv
    else error("invalid npm tool " + $k + ": require package, version x.y.z, sha512 integrity, bin, source owner/repo, license MIT or Apache-2.0 and register clients/tool_catalog_profile") end' "$f"
}

# The exact registry tarball, checked against its integrity, or nothing.
_npm_tool_fetch() ( # package version integrity destination
  set -euo pipefail
  local package="$1" version="$2" integrity="$3" dest="$4" want got
  curl -fSL "https://registry.npmjs.org/$package/-/${package##*/}-$version.tgz" -o "$dest"
  want="$(printf '%s' "${integrity#sha512-}" | base64 -d | od -An -v -tx1 | tr -d ' \n')"
  got="$(sha512sum < "$dest")"
  [ "${got%% *}" = "$want" ] || { echo "integrity mismatch: $package@$version" >&2; exit 1; }
)

# The package's own engines range for node, read from the verified tarball,
# against the node npm would install it under: only `^X.Y.Z`, `>=X.Y.Z` and
# `X.Y.Z` clauses joined by `||` are understood, and a range with none of
# them is refused rather than guessed at.
_npm_engine_ok() { # node-version range
  local v="${1#v}" range="$2" clause min known=0
  local IFS='|'
  for clause in $range; do
    clause="${clause// /}"
    [ -n "$clause" ] || continue
    case "$clause" in
      '^'*) min="${clause#^}" ;;
      '>='*) min="${clause#>=}" ;;
      *) min="$clause" ;;
    esac
    [[ "$min" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
    known=1
    case "$clause" in
      '^'*) [ "${v%%.*}" = "${min%%.*}" ] && ! cel_version_lt "$v" "$min" && return 0 ;;
      '>='*) ! cel_version_lt "$v" "$min" && return 0 ;;
      *) [ "$v" = "$min" ] && return 0 ;;
    esac
  done
  [ "$known" = 1 ] || return 2
  return 1
}

# REA reads PI_CODING_AGENT_DIR for omp's root AND pi's, OPENCODE_CONFIG,
# OPENCODE_CONFIG_DIR and CLAUDE_CONFIG_DIR for those clients' files - and a
# caller inside a cel launch carries a workspace overlay or private dir in
# them. So each call gets exactly the root cel launches that agent with
# (gateway_omp_dir / gateway_pi_dir, which honour CEL_OMP_AGENT_DIR and
# CEL_PI_AGENT_DIR) and none of the inherited overlays or profiles.
_npm_tool_run() { # agent-root command...
  local root="$1"; shift
  env -u OPENCODE_CONFIG -u OPENCODE_CONFIG_CONTENT -u OPENCODE_CONFIG_DIR -u CLAUDE_CONFIG_DIR \
    -u OMP_PROFILE -u PI_PROFILE -u PI_CONFIG_DIR PI_CODING_AGENT_DIR="$root" "$@" </dev/null
}

_npm_tool_align() { # name bin profile agent-root client...
  local name="$1" bin="$2" profile="$3" root="$4" c out
  shift 4
  local -a flags=()
  for c in "$@"; do flags+=(--client "$c"); done
  if out="$(_npm_tool_run "$root" "$bin" doctor "${flags[@]}" --skill --format json 2>/dev/null)" \
      && jq -e '.healthy == true' <<< "$out" >/dev/null 2>&1; then
    c_ok "$name: $* already aligned"
    return 0
  fi
  _npm_tool_run "$root" "$bin" setup --yes "${flags[@]}" --tool-catalog-profile "$profile" \
    || { c_err "$name setup for $* failed"; return 1; }
  c_ok "$name: registered $* ($profile)"
}

# CODEX HAS NO GUARD HOOK, so REA's tools that run a program (lib/guard.sh
# GUARD_REA_RUNS, which every other runtime's guard judges as a shell line)
# are switched off in codex's own registration: added to `disabled_tools` in
# [mcp_servers.rea] of ~/.codex/config.toml, which REA keeps as the caller's
# policy when its setup rewrites the entry. The user's own entries stay; a
# config codex has no REA in is left as it is, and one that cannot be edited
# with certainty is left alone with a warning.
_npm_tool_codex_off() { # <server>
  local here="${BASH_SOURCE[0]%/*}" tools out
  tools="$(. "$here/guard.sh" && printf '%s' "$GUARD_REA_RUNS")" || { c_warn "$1: REA's command tools not switched off in codex (lib/guard.sh does not load)"; return 0; }
  # shellcheck disable=SC2086 # one tool name per word
  if out="$(python3 "$here/../tools/codex/mcp-disabled-tools.py" "$HOME/.codex/config.toml" "$1" $tools 2>&1)"; then
    [ -z "$out" ] || c_ok "$1: $out"
  else
    c_warn "$1: REA's tools that run a program are NOT switched off in codex (${out#mcp-disabled-tools.py: }) - codex has no guard hook, so a codex agent can call them"
  fi
}

# The policy alone, for every npm tool that registers with codex: what
# install_npm_tools ends each tool with, and what `cel update` converges on
# every run, --skip-agents included - it is a setting in codex's config, not
# an agent install or restart (lib/update.sh _update_safety_settings).
_npm_tool_codex_policy() { # <name> <clients>
  case " $2 " in *" codex "*) [ "$1" != rea ] || _npm_tool_codex_off rea ;; esac
}
npm_tools_codex_policy() {
  local rows name clients
  rows="$(_npm_tools_rows)" || { c_err "invalid npm_tools in externals.yaml - codex's tool policy not checked"; return 1; }
  [ -n "$rows" ] || return 0
  while IFS=$'\t' read -r name _ _ _ _ _ clients; do
    _npm_tool_codex_policy "$name" "$clients"
  done <<< "$rows"
}

install_npm_tools() {
  local rows name package version integrity bin profile clients prefix have_v tmp c pi
  rows="$(_npm_tools_rows)" || { c_err "invalid npm_tools in externals.yaml - nothing installed"; return 1; }
  [ -n "$rows" ] || return 0
  c_hd "npm tools"
  have npm || { c_err "npm tools need node's npm on PATH (agents.yaml base_tools node)"; return 1; }
  while IFS=$'\t' read -r name package version integrity bin profile clients; do
    prefix="$(npm prefix -g)" || return
    have_v="$(jq -r '.version // empty' "$(npm root -g)/$package/package.json" 2>/dev/null || true)"
    if [ -n "$have_v" ] && ! cel_version_lt "$have_v" "$version"; then
      c_ok "$name: $package $have_v installed (pin $version; kept)"
    else
      tmp="$(mktemp -d)" || return
      # one flat name: a scoped package's own name would need a directory
      if ! _npm_tool_fetch "$package" "$version" "$integrity" "$tmp/package.tgz"; then
        rm -rf "$tmp"; c_err "$name: $package@$version not installed (download or integrity check failed)"; return 1
      fi
      # Its own engines range, from the verified bytes, before npm runs: an
      # older node is retained by install_base, and npm would only fail late.
      local engines node_v
      engines="$(tar -xzOf "$tmp/package.tgz" package/package.json 2>/dev/null | jq -r '.engines.node // empty' 2>/dev/null)" || engines=""
      if [ -n "$engines" ]; then
        node_v="$(node --version 2>/dev/null)" || node_v=""
        if [ -z "$node_v" ] || ! _npm_engine_ok "$node_v" "$engines"; then
          rm -rf "$tmp"
          c_err "$name: $package@$version needs node $engines, but this node is ${node_v:-missing} - select a supported node (mise use -g node@lts, which agents.yaml base_tools records), then rerun cel setup"
          return 1
        fi
      fi
      # npm runs the package's install scripts (REA's frida binding needs one).
      npm install -g --no-fund --no-audit "$tmp/package.tgz" || { rm -rf "$tmp"; c_err "$name: npm install failed"; return 1; }
      rm -rf "$tmp"
      ! have mise || mise reshim >/dev/null 2>&1 || true
      c_ok "$name: $package $version installed"
    fi
    [ -x "$prefix/bin/$bin" ] || { c_err "$name: $prefix/bin/$bin missing after install"; return 1; }
    local -a main=()
    pi=0
    for c in $clients; do if [ "$c" = pi ]; then pi=1; else main+=("$c"); fi; done
    if [ "${#main[@]}" -gt 0 ]; then
      _npm_tool_align "$name" "$prefix/bin/$bin" "$profile" "$(gateway_omp_dir)" "${main[@]}" || return
    fi
    if [ "$pi" = 1 ]; then
      _npm_tool_align "$name" "$prefix/bin/$bin" "$profile" "$(gateway_pi_dir)" pi || return
    fi
    # REA's command tools, for the one runtime without a guard hook
    _npm_tool_codex_policy "$name" "$clients"
  done <<< "$rows"
}

setup_runtime() {
  # shellcheck source=lib/rt.sh
  . "${BASH_SOURCE[0]%/*}/rt.sh"
  [ -f "$CEL_ROOT/rust/Cargo.toml" ] || return 0
  c_hd "Rust runtime"
  rt_toolchain_install || return 1
  # Under an update hold no other version is installed: a runtime that is the checkout's own is left as it is, and one
  # that is not is not moved (lib/update-hold.sh _uh_install_refused).
  . "${BASH_SOURCE[0]%/*}/update-hold.sh"
  if [ "$(rt_runtime_commit 2>/dev/null || true)" != "$(rt_checkout_commit)" ] && _uh_install_refused; then return 1; fi
  rt_ensure || { c_err "the runtime did not build - see above"; return 1; }
  install_disk_units || c_warn "the disk timers were left as they were - see above"
  # shellcheck source=lib/rex.sh
  . "${BASH_SOURCE[0]%/*}/rex.sh"
  rex_log_level_units || c_warn "the Rex unit's log level was left as it was - see above"
  c_ok "runtime $(rt_runtime_commit | cut -c1-12) ($(rt_bin_dir))"
  setup_sandbox_units
  setup_a2a_unit || c_warn "the A2A unit was left as it was - see above"
  sandbox_image_ensure || c_warn "sandbox image: not built - see above; retry with: cel update"
}

# THE LOCAL-DOCKER SANDBOX IMAGE (docs/sandboxes.md): `cel-sandbox-base:local`,
# built from docker/sandbox-base/ by `cel setup` and every `cel update`'s
# reconcile pass. It carries the sha256 of the Dockerfile it was built from
# (cel.sandbox-base.sha256) and is rebuilt only when that differs, so an
# unchanged Dockerfile builds nothing. `docker build -t` moves the tag only
# when the build succeeds: until then the previous image stays in use. It is
# labelled cel.keep=true, so the steward's Docker sweep never deletes it. No
# usable Docker is one quiet note, never a failure. Under the suite only the
# docker named by CEL_SANDBOX_DOCKER (a stub) is ever called - never the box's.
SANDBOX_BASE_IMAGE=cel-sandbox-base:local
_sandbox_docker() { # -> the docker to call, or 1 when none is usable
  local d=docker
  if [ -n "${CEL_TESTING:-}" ]; then d="${CEL_SANDBOX_DOCKER:-}"; [ -n "$d" ] || return 1; fi
  command -v "$d" >/dev/null 2>&1 && "$d" info >/dev/null 2>&1 || return 1
  printf '%s' "$d"
}
sandbox_image_state() { # -> current | stale | missing | no-docker | none (no Dockerfile)
  local df="$CEL_ROOT/docker/sandbox-base/Dockerfile" d have
  [ -f "$df" ] || { printf none; return 0; }
  d="$(_sandbox_docker)" || { printf no-docker; return 0; }
  have="$("$d" image inspect -f '{{index .Config.Labels "cel.sandbox-base.sha256"}}' "$SANDBOX_BASE_IMAGE" 2>/dev/null)" \
    || { printf missing; return 0; }
  if [ "$have" = "$(sha256sum "$df" | cut -d' ' -f1)" ]; then printf current; else printf stale; fi
}
# BUILDING IT NEEDS ROOM. On 2026-12-16 the image was pruned at 1 GB free and
# the next update would have built it straight back into a nearly full disk.
# The build goes ahead only when the disk keeps the box's free-space floor AFTER
# it (boxguard_build_room: FREE_FLOOR_GB, whole GiB, 20 when unset; 0 turns it
# off). The build takes the size of the image it replaces, or
# SANDBOX_IMAGE_BUILD_GB_DEFAULT for a first build. Otherwise the build is skipped
# with one warning, the rest of the update goes on, a later update builds it,
# and doctor says what it needs. Free space is the filesystem holding $HOME; one
# that cannot be read never holds a build back.
SANDBOX_IMAGE_BUILD_GB_DEFAULT=3
image_build_bytes() { # <docker> <the image it replaces, or empty> <default GiB> -> bytes
  local b=""
  if [ -n "$1" ] && [ -n "$2" ]; then
    b="$("$1" image inspect --format '{{json .}}' "$2" 2>/dev/null | jq -r '.Size // empty' 2>/dev/null)" || b=""
  fi
  case "$b" in '' | *[!0-9]*) b=$(($3 * BOXGUARD_GIB)) ;; esac
  printf '%s' "$b"
}
sandbox_image_room() { # -> 0 when there is room to build it; else 1, saying why
  local d
  d="$(_sandbox_docker)" || d=""
  boxguard_build_room "$(image_build_bytes "$d" "$SANDBOX_BASE_IMAGE" "$SANDBOX_IMAGE_BUILD_GB_DEFAULT")"
}
sandbox_image_ensure() {
  local state d sum old log room rc=0
  state="$(sandbox_image_state)"
  case "$state" in
    none | current) return 0 ;;
    no-docker) c_ok "sandbox image: no usable Docker here - $SANDBOX_BASE_IMAGE not built (only the local-docker provider needs it)"; return 0 ;;
  esac
  if ! room="$(sandbox_image_room)"; then
    c_warn "sandbox image: $SANDBOX_BASE_IMAGE not built - $room; $([ "$state" = stale ] && printf 'the previous image stays in use, and ')a later cel update builds it"
    return 0
  fi
  d="$(_sandbox_docker)" || return 0
  sum="$(sha256sum "$CEL_ROOT/docker/sandbox-base/Dockerfile" | cut -d' ' -f1)"
  old="$("$d" image inspect -f '{{.Id}}' "$SANDBOX_BASE_IMAGE" 2>/dev/null || true)"
  log="$(mktemp)"
  cmd_build_slot "$d" build -q --label cel.keep=true --label "cel.sandbox-base.sha256=$sum" \
    -t "$SANDBOX_BASE_IMAGE" "$CEL_ROOT/docker/sandbox-base" >"$log" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    c_err "sandbox image: building $SANDBOX_BASE_IMAGE failed (exit $rc)$([ "$state" = stale ] && printf ' - the previous image stays in use'):"
    tail -n 20 "$log" | sed 's/^/      /'
    rm -f "$log"
    return 1
  fi
  rm -f "$log"
  # The image it replaced is untagged now; one a container still uses stays.
  [ -z "$old" ] || [ "$old" = "$("$d" image inspect -f '{{.Id}}' "$SANDBOX_BASE_IMAGE" 2>/dev/null)" ] \
    || "$d" rmi "$old" >/dev/null 2>&1 || true
  c_ok "sandbox image: $SANDBOX_BASE_IMAGE built from docker/sandbox-base/Dockerfile (${sum:0:12})"
}

# THE DAYTONA SNAPSHOT FOLLOWS THE INSTALLED IMAGE RECIPE (docs/sandboxes.md
# "The agent image"). Agent and offload sandboxes on Daytona boot the default
# snapshot, and until 2026-12-08 only a push by hand moved it: a merged
# change to docker/sandbox-base/Dockerfile was installed here and never
# reached Daytona. Now every `cel update`'s reconcile pass asks the runtime
# (`cel sandbox image status`, which reads this host alone) and, when the
# default is not the installed recipe's, starts `cel sandbox image refresh
# --provider daytona --auto` DETACHED, with a log of its own
# (sandbox_snapshot_log): it builds the snapshot at Daytona, boots one
# sandbox from it, runs the agent CLIs and cargo there, and only then makes
# it the default; a failure leaves the default as it was and tells root,
# once. The update never waits for it and never fails for it. Nothing is
# started when Daytona is not configured, when no registered workspace
# allows Daytona sandboxes (its workspace.yaml `sandbox:`), or for a recipe
# whose refresh already failed (that is said, with the way to try again). It
# costs a few minutes of one sandbox - said here, checked against the
# month's ceiling by the refresh and booked in the spend ledger. Under the
# suite only a Daytona on loopback (the tests' fake) is ever asked: the URL
# of the API a new sandbox goes to (v2 whenever a Daytona key is configured,
# v0 only when CEL_SANDBOX_DAYTONA_API=v0 pins it).
SANDBOX_SNAPSHOT_UNIT=cel-sandbox-image-refresh
sandbox_snapshot_log() { printf '%s' "${XDG_DATA_HOME:-$HOME/.local/share}/cel/sandbox/image-refresh.log"; }
sandbox_snapshot_follow() {
  local cel="$CEL_ROOT/bin/cel" js name ws="" w d n=0 log
  [ -f "$CEL_ROOT/docker/sandbox-base/Dockerfile" ] || return 0
  js="$("$cel" sandbox image status --provider daytona 2>/dev/null)" || return 0
  [ "$(jq -r '.configured' <<<"$js" 2>/dev/null)" = true ] || return 0
  [ "$(jq -r '.current' <<<"$js")" != true ] || return 0
  name="$(jq -r '.recipe.name' <<<"$js")"
  if [ "$(jq -r '.failed != null' <<<"$js")" = true ]; then
    c_warn "sandbox snapshot: $name (the installed image recipe's) did not become the default at Daytona: $(jq -r '.failed.why' <<<"$js"). Sandboxes boot $(jq -r '.default.name // "no snapshot"' <<<"$js"). Root was told; once the cause is fixed: cel sandbox image refresh --provider daytona"
    return 0
  fi
  if cel_under_suite; then
    case "$(jq -r '.keys[.api].url // ""' <<<"$js")" in http://127.0.0.1:*) ;; *) return 0 ;; esac
  fi
  # shellcheck source=lib/registry.sh
  . "${BASH_SOURCE[0]%/*}/registry.sh"
  # shellcheck source=lib/workspace.sh
  . "${BASH_SOURCE[0]%/*}/workspace.sh"
  while IFS= read -r w; do
    [ -n "$w" ] || continue
    n=$((n + 1))
    d="$(registry_path "$w" 2>/dev/null)" || d=""
    # No workspace.yaml: no switch to turn, as the runtime reads it.
    if [ -n "$d" ] && [ -f "$d/workspace.yaml" ] && ! ws_sandbox_allows "$d" daytona >/dev/null 2>&1; then continue; fi
    ws="$w"; break
  done < <(registry_names 2>/dev/null)
  if [ "$n" -gt 0 ] && [ -z "$ws" ]; then
    c_ok "sandbox snapshot: $name not built at Daytona - no workspace allows Daytona sandboxes (sandbox: in its workspace.yaml)"
    return 0
  fi
  log="$(sandbox_snapshot_log)"
  if _sandbox_snapshot_detach "$log" "$name" "$cel" sandbox image refresh --provider daytona --auto --workspace "${ws:--}"; then
    c_ok "sandbox snapshot: the default at Daytona is not the installed image recipe's - building $name, testing it in one sandbox and making it the default, in the background (a few minutes of one sandbox, about USD 0.01, booked in the spend ledger). Its log: $log - a failure leaves the default as it is, and root is told"
  else
    c_warn "sandbox snapshot: the refresh of $name could not be started - run it: cel sandbox image refresh --provider daytona"
  fi
  return 0
}
# Runs <cmd...> detached from the update, its output appended to <log>: a
# transient user unit where there is a user manager - a cgroup of its own, so
# it outlives an update that a unit or an agent's session ran (a plain setsid
# would die with it: lib/dash.sh) - else setsid. A unit still running is left
# to finish; the refresh holds a lock of its own besides. Under the suite
# never the live user manager.
_sandbox_snapshot_detach() { # <log> <snapshot name> <cmd...>
  local log="$1" name="$2" v; shift 2
  ( umask 077; mkdir -p "${log%/*}" ) || return 1
  printf '\n== %s cel update: %s ==\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$name" >>"$log" || return 1
  if [ -z "${CEL_TESTING:-}" ] && have systemd-run && systemctl --user show-environment >/dev/null 2>&1; then
    systemctl --user is-active --quiet "$SANDBOX_SNAPSHOT_UNIT.service" 2>/dev/null && return 0
    local -a envs=(--setenv=PATH="$PATH" --setenv=HOME="$HOME" --setenv=CEL_ROOT="$CEL_ROOT")
    for v in XDG_DATA_HOME XDG_STATE_HOME XDG_CONFIG_HOME CEL_REGISTRY; do
      [ -z "${!v:-}" ] || envs+=(--setenv="$v=${!v}")
    done
    systemd-run --user --quiet --collect --unit "$SANDBOX_SNAPSHOT_UNIT" "${envs[@]}" \
      -p StandardOutput="append:$log" -p StandardError="append:$log" "$@" && return 0
  fi
  setsid nohup "$@" >>"$log" 2>&1 </dev/null &
}

# THE TWO SANDBOX UNITS (docs/sandboxes.md) are installed unit files, never
# systemd-run transients (those vanish when the user manager restarts). Each
# reads only its own key file: the proxy's holds the gateway key alone, the
# lifecycle unit's the provider keys (none for local-docker). Key files are
# checked every run and rewritten when they differ, so a rotated gateway key
# reaches the proxy on the next `cel update`. Under the suite only a fixture
# unit dir (CEL_SYSTEMD_DIR, with a stub systemctl) is touched - never the
# live manager. With --defer-restart (cel update's reconcile pass) nothing is
# restarted here: the units this run started go to RT_UNITS_STARTED, the
# running ones it changed to RT_UNITS_STALE, and rt_units_follow_current
# restarts each at most once.
_sandbox_unit_dir() { printf '%s' "${CEL_SYSTEMD_DIR:-$HOME/.config/systemd/user}"; }
_sandbox_proxy_gateway_env() { printf '%s/cel/sandbox/proxy-gateway.env' "${XDG_DATA_HOME:-$HOME/.local/share}"; }
_SANDBOX_HAND_GATEWAY_DROPIN='[Service]
# Temporary (celestial-orch, 2026-12-04): the proxy defaults to 8317, this box gateway is on gateway.port. Removed when install writes CEL_SANDBOX_GATEWAY itself.
Environment=CEL_SANDBOX_GATEWAY=http://127.0.0.1:47411
'
setup_sandbox_units() { # [--defer-restart]
  local src="$CEL_ROOT/systemd" dir keys u changed=0 gwkey before proxy_changed=0 life_changed=0 defer=0 gwenv want
  [ "${1:-}" = --defer-restart ] && defer=1
  [ -f "$src/cel-sandbox-proxy.service" ] || return 0
  # shellcheck source=lib/rt.sh
  . "${BASH_SOURCE[0]%/*}/rt.sh"
  if ! rt_have_user_manager; then
    [ -n "${CEL_TESTING:-}" ] || c_warn "sandbox units: no systemctl - not installed"
    return 0
  fi
  dir="$(_sandbox_unit_dir)"; keys="$(rt_sandbox_keys_dir)"
  gwkey="$(cat "${CEL_GATEWAY_STATE:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/gateway}/api-key" 2>/dev/null || true)"
  # The `<` error is the shell's, not cksum's, so 2>/dev/null cannot hide it:
  # guard it, or a first install prints "No such file or directory".
  before=""; [ ! -f "$keys/proxy.env" ] || before="$(cksum <"$keys/proxy.env")"
  rt_sandbox_proxy_env_write "$gwkey" \
    && { [ -f "$keys/lifecycle.env" ] || ( umask 077
      printf '# cel-sandbox-lifecycle.service: provider keys only (none for local-docker).\n' >"$keys/lifecycle.env" ); } \
    || { c_err "sandbox units: cannot write their key files in $keys"; return 1; }
  [ "$before" = "$(cksum <"$keys/proxy.env" 2>/dev/null || true)" ] || proxy_changed=1
  # The gateway's address (gateway.port, lib/gateway.sh), in a file of its
  # own beside the key folder: it is no secret. A changed port rewrites it,
  # and a running proxy is restarted below to read it.
  gwenv="$(_sandbox_proxy_gateway_env)"
  want="# cel-sandbox-proxy.service: the gateway's address (gateway.port); no secret."$'\n'"CEL_SANDBOX_GATEWAY=$(gateway_url)"
  if [ "$(cat "$gwenv" 2>/dev/null)" != "$want" ]; then
    { printf '%s\n' "$want" >"$gwenv.tmp.$$" && mv -f "$gwenv.tmp.$$" "$gwenv"; } \
      || { rm -f "$gwenv.tmp.$$"; c_err "sandbox units: cannot write $gwenv"; return 1; }
    proxy_changed=1
  fi
  mkdir -p "$dir"
  # The drop-in written by hand on one live box before setup wrote the
  # address itself: removed only when it is exactly that, byte for byte.
  if [ -f "$dir/cel-sandbox-proxy.service.d/gateway.conf" ] \
    && [ "$(cat "$dir/cel-sandbox-proxy.service.d/gateway.conf"; printf x)" = "$_SANDBOX_HAND_GATEWAY_DROPIN"x ]; then
    rm -f "$dir/cel-sandbox-proxy.service.d/gateway.conf"
    rmdir "$dir/cel-sandbox-proxy.service.d" 2>/dev/null || true
    changed=1 proxy_changed=1
  fi
  for u in cel-sandbox-proxy.service cel-sandbox-lifecycle.service; do
    if ! cmp -s "$src/$u" "$dir/$u"; then
      cp "$src/$u" "$dir/$u.tmp" && mv -f "$dir/$u.tmp" "$dir/$u" && changed=1
      case "$u" in cel-sandbox-proxy.service) proxy_changed=1 ;; *) life_changed=1 ;; esac
    fi
  done
  [ "$changed" -eq 0 ] || systemctl --user daemon-reload >/dev/null 2>&1 || true
  # `enable --now` starts a stopped unit but leaves a running one as it is:
  # a running proxy whose key file or unit changed, and a running lifecycle
  # unit whose unit changed, are restarted to read them. Units already
  # enabled and running are not touched at all.
  local proxy_was life_was
  proxy_was="$(systemctl --user is-active cel-sandbox-proxy.service 2>/dev/null || true)"
  life_was="$(systemctl --user is-active cel-sandbox-lifecycle.service 2>/dev/null || true)"
  if [ "$proxy_was $life_was" = "active active" ] \
    && systemctl --user is-enabled cel-sandbox-proxy.service >/dev/null 2>&1 \
    && systemctl --user is-enabled cel-sandbox-lifecycle.service >/dev/null 2>&1; then
    c_ok "sandbox units: cel-sandbox-proxy, cel-sandbox-lifecycle"
  elif systemctl --user enable --now cel-sandbox-proxy.service cel-sandbox-lifecycle.service >/dev/null 2>&1; then
    c_ok "sandbox units: cel-sandbox-proxy, cel-sandbox-lifecycle"
    [ "$proxy_was" = active ] || RT_UNITS_STARTED+="cel-sandbox-proxy.service "
    [ "$life_was" = active ] || RT_UNITS_STARTED+="cel-sandbox-lifecycle.service "
  else
    c_warn "sandbox units installed in $dir but not started - see: systemctl --user status cel-sandbox-proxy cel-sandbox-lifecycle"
  fi
  if [ "$defer" = 1 ]; then
    [ "$proxy_changed" -eq 0 ] || [ "$proxy_was" != active ] || RT_UNITS_STALE+="cel-sandbox-proxy.service "
    [ "$life_changed" -eq 0 ] || [ "$life_was" != active ] || RT_UNITS_STALE+="cel-sandbox-lifecycle.service "
  else
    if [ "$proxy_changed" -eq 1 ] && [ "$proxy_was" = active ]; then
      systemctl --user restart cel-sandbox-proxy.service >/dev/null 2>&1 \
        || c_warn "cel-sandbox-proxy did not restart onto its new key file - systemctl --user restart cel-sandbox-proxy"
    fi
    if [ "$life_changed" -eq 1 ] && [ "$life_was" = active ]; then
      systemctl --user restart cel-sandbox-lifecycle.service >/dev/null 2>&1 \
        || c_warn "cel-sandbox-lifecycle did not restart onto its new unit - systemctl --user restart cel-sandbox-lifecycle"
    fi
  fi
  [ -n "$gwkey" ] || c_warn "sandbox proxy: no gateway key yet (cel gateway) - it refuses every request until there is one"
  return 0
}

# A RUNTIME FROM BEFORE THE SANDBOX UNITS (a rollback past them) cannot run
# their jobs: they are stopped and disabled - never restarted onto it, where
# they would fail in a loop - and the update says sandboxes are unavailable.
# Moving forward again starts them (setup_sandbox_units). Silent when they
# are neither running nor enabled.
sandbox_units_park() {
  # shellcheck source=lib/rt.sh
  . "${BASH_SOURCE[0]%/*}/rt.sh"
  rt_have_user_manager || return 0
  local u on=0
  for u in cel-sandbox-proxy.service cel-sandbox-lifecycle.service; do
    if systemctl --user is-active "$u" >/dev/null 2>&1 || systemctl --user is-enabled "$u" >/dev/null 2>&1; then on=1; fi
  done
  [ "$on" = 1 ] || return 0
  if ! systemctl --user disable --now cel-sandbox-proxy.service cel-sandbox-lifecycle.service >/dev/null 2>&1; then
    c_warn "sandboxes are unavailable on this version, and their units could not be stopped - systemctl --user disable --now cel-sandbox-proxy cel-sandbox-lifecycle"
    return 1
  fi
  c_warn "sandboxes are unavailable on this version: runtime $(rt_runtime_commit 2>/dev/null | cut -c1-12) has no cel sandbox-proxy/sandbox-lifecycle, so their units are stopped and disabled; updating to a version that has them starts them again"
  return 0
}

# CORE'S A2A UNIT (docs/a2a.md) is optional: installed beside the sandbox
# units - by `cel setup`, and by `cel update` only on a runtime that has
# their jobs, where they are installed - and running exactly while the owner
# has it on (`on: true` in its config, which `cel a2a on` writes and `cel a2a
# off` clears). A box where `cel a2a on` never ran gets the unit file and no
# running service. Where the sandbox units are parked (a runtime without
# their jobs), on a runtime without `cel a2a-serve`, or in a checkout with no
# unit (a rollback's pass runs this code in the older checkout) it is parked
# too: stopped and disabled, its file and config left, so moving forward
# starts it again. --restart (`cel a2a on`, which may have changed the port
# or address) restarts a running one; --defer-restart (cel update's
# reconcile pass) leaves it to rt_units_follow_current, as
# setup_sandbox_units does. Under the suite only a fixture unit dir
# (CEL_SYSTEMD_DIR) is touched.
A2A_UNIT=cel-a2a.service
_a2a_config() { printf '%s/cel/a2a/config.json' "${XDG_DATA_HOME:-$HOME/.local/share}"; }
a2a_unit_park() { # [why] - stops and disables an installed unit that runs; writes nothing
  # shellcheck source=lib/rt.sh
  . "${BASH_SOURCE[0]%/*}/rt.sh"
  rt_have_user_manager || return 0
  # no unit file, nothing systemd could be running
  [ -f "$(_sandbox_unit_dir)/$A2A_UNIT" ] || return 0
  [ "$(systemctl --user is-active "$A2A_UNIT" 2>/dev/null)" = active ] \
    || systemctl --user is-enabled "$A2A_UNIT" >/dev/null 2>&1 || return 0
  systemctl --user disable --now "$A2A_UNIT" >/dev/null 2>&1 \
    || { c_warn "a2a unit: could not be stopped - systemctl --user disable --now $A2A_UNIT"; return 1; }
  c_warn "A2A for core is unavailable here${1:+ ($1)}: its unit is stopped and disabled; a cel update to a version that has it starts it again"
}
setup_a2a_unit() { # [--restart | --defer-restart]
  local src="$CEL_ROOT/systemd/$A2A_UNIT" dir mode="${1:-}" changed=0 want=off was
  [ -f "$src" ] || { a2a_unit_park "this checkout has no $A2A_UNIT"; return; }
  # shellcheck source=lib/rt.sh
  . "${BASH_SOURCE[0]%/*}/rt.sh"
  rt_have_user_manager || return 0
  rt_runtime_has_a2a "$(rt_bin_dir)/cel" \
    || { a2a_unit_park "runtime $(rt_runtime_commit 2>/dev/null | cut -c1-12) has no cel a2a-serve"; return; }
  dir="$(_sandbox_unit_dir)"
  mkdir -p "$dir" || return 1
  if ! cmp -s "$src" "$dir/$A2A_UNIT"; then
    { cp "$src" "$dir/$A2A_UNIT.tmp" && mv -f "$dir/$A2A_UNIT.tmp" "$dir/$A2A_UNIT"; } \
      || { rm -f "$dir/$A2A_UNIT.tmp"; c_warn "a2a unit: cannot write $dir/$A2A_UNIT"; return 1; }
    changed=1
    systemctl --user daemon-reload >/dev/null 2>&1 || true
  fi
  jq -e '.on == true' "$(_a2a_config)" >/dev/null 2>&1 && want=on
  was="$(systemctl --user is-active "$A2A_UNIT" 2>/dev/null || true)"
  if [ "$want" = off ]; then
    if [ "$was" = active ] || systemctl --user is-enabled "$A2A_UNIT" >/dev/null 2>&1; then
      systemctl --user disable --now "$A2A_UNIT" >/dev/null 2>&1 \
        || { c_warn "a2a unit: could not be stopped - systemctl --user disable --now $A2A_UNIT"; return 1; }
      c_ok "a2a unit: stopped ($A2A_UNIT; cel a2a on starts it)"
    fi
    return 0
  fi
  if [ "$was" != active ] || ! systemctl --user is-enabled "$A2A_UNIT" >/dev/null 2>&1; then
    systemctl --user enable --now "$A2A_UNIT" >/dev/null 2>&1 \
      || { c_warn "a2a unit: not started - systemctl --user status $A2A_UNIT"; return 1; }
    [ "$was" = active ] || RT_UNITS_STARTED+="$A2A_UNIT "
  fi
  if [ "$was" = active ]; then
    if [ "$mode" = --restart ] || { [ "$changed" = 1 ] && [ "$mode" != --defer-restart ]; }; then
      systemctl --user restart "$A2A_UNIT" >/dev/null 2>&1 \
        || { c_warn "a2a unit: did not restart - systemctl --user restart $A2A_UNIT"; return 1; }
    elif [ "$changed" = 1 ]; then
      RT_UNITS_STALE+="$A2A_UNIT "
    fi
  fi
  c_ok "a2a unit: running ($A2A_UNIT)"
}

# THE DISK-HEADROOM TIMERS RUN THE RUST CONTROLLER (docs/disk-headroom.md).
# The four timers and their services are the box's own; this changes only
# what each service runs, through one drop-in (50-headroom.conf). Names,
# schedules and every other line stay as they are, and no unit is started,
# stopped, enabled or disabled here: the next timer tick runs the new command.
DISK_UNITS="cel-disk-monitor:monitor cel-disk-release-drain:release-drain cel-disk-drain:drain cel-disk-retire:retire"
DISK_DROPIN=50-headroom.conf
DISK_DROPIN_HEADER="# Managed by cel setup (lib/install.sh): this timer runs the Rust disk-headroom controller."
# The retired Python installer's drop-ins are ours to replace.
DISK_DROPIN_LEGACY="# Managed by Celestial disk-headroom installer. Standalone scripts remain unchanged."

_disk_unit_escape() { # <value> -> the value inside a quoted systemd assignment
  local v="$1"
  v="${v//\\/\\\\}"; v="${v//\"/\\\"}"; v="${v//%/%%}"; v="${v//\$/\$\$}"
  printf '%s' "$v"
}

disk_unit_dropin() { # <mode> -> the drop-in text
  printf '%s\n' "$DISK_DROPIN_HEADER" \
    '[Unit]' 'Description=Celestial serialized disk headroom maintenance' \
    '[Service]' 'ExecStart=' "ExecStart=%h/.local/share/cel/bin/current/cel disk $1" \
    'TimeoutStartSec=2460' 'KillMode=control-group' 'SuccessExitStatus=75' 'UMask=0077' \
    "Environment=\"CEL_ROOT=$(_disk_unit_escape "$CEL_ROOT")\"" \
    "Environment=\"PATH=$(_disk_unit_escape "$HOME/.local/bin:$CEL_ROOT/bin:$HOME/.local/share/mise/shims:/usr/local/bin:/usr/bin:/bin")\""
}

# The Python controller's installed wrapper (outside the checkout, left by
# the retired installer) and its verb per mode: where the timers point when
# `current` is a runtime from before `cel disk` (a rollback).
DISK_PY_WRAPPER_REL=.local/bin/cel-disk-headroom
_disk_py_verb() { # <mode>
  case "$1" in
    monitor) printf 'run' ;;
    release-drain) printf 'handler release-drain' ;;
    drain) printf 'handler ordinary-drain' ;;
    retire) printf 'handler preservation-retire' ;;
  esac
}

disk_unit_dropin_python() { # <mode> -> the drop-in the retired installer wrote
  printf '%s\n' "$DISK_DROPIN_LEGACY" \
    '[Unit]' 'Description=Celestial serialized disk headroom maintenance' \
    '[Service]' 'ExecStart=' "ExecStart=\"$(_disk_unit_escape "$HOME/$DISK_PY_WRAPPER_REL")\" $(_disk_py_verb "$1")" \
    'TimeoutStartSec=2460' 'KillMode=control-group' 'SuccessExitStatus=75' 'UMask=0077' \
    "Environment=\"PATH=$(_disk_unit_escape "$HOME/.local/bin:$CEL_ROOT/bin:$HOME/.local/share/mise/shims:/usr/local/bin:/usr/bin:/bin")\""
}

# Does the runtime at <bin> have `cel disk`? A runtime from before it does
# not. Its output is read whole: `cel disk` alone exits 2 after its usage, and
# under bin/cel's pipefail a pipeline would take that status as the answer.
_disk_runtime_has_disk() {
  local out
  out="$("$1" disk 2>&1)" || true
  grep -q '^usage: cel disk' <<<"$out"
}

_disk_dropin_ours() { # <file>
  local first
  IFS= read -r first < "$1" || return 1
  [ "$first" = "$DISK_DROPIN_HEADER" ] || [ "$first" = "$DISK_DROPIN_LEGACY" ]
}

_disk_sets_execstart() { # <file> - an uncommented ExecStart= line
  grep -Eq '^[[:space:]]*ExecStart[[:space:]]*=' "$1" 2>/dev/null
}

# Does any disk timer's drop-in run `current`'s `cel disk`?
disk_dropins_name_current() {
  local dir="${CEL_SYSTEMD_DIR:-$HOME/.config/systemd/user}"
  grep -lsx 'ExecStart=%h/.local/share/cel/bin/current/cel disk .*' "$dir"/cel-disk-*.service.d/"$DISK_DROPIN" >/dev/null
}

# Points every installed disk timer's service at `cel disk <mode>`. A box
# without the units, or without a built runtime, is left as it is. Refuses,
# writing nothing, while a disk pass holds the controller's lock, when a
# 50-headroom.conf is not ours, when a later drop-in (local or loaded by
# the manager) sets ExecStart over ours, or from any checkout but the
# installed plane (its drop-ins carry CEL_ROOT; lib/common.sh). A failed
# write or reload restores every drop-in it replaced, modes included, and
# reloads again. Under the suite only a fixture unit dir (CEL_SYSTEMD_DIR) is
# touched - never the box's.
install_disk_units() { # [--python]: point the timers at the Python wrapper whatever `current` is
  if [ -n "${CEL_TESTING:-}" ] && [ -z "${CEL_SYSTEMD_DIR:-}" ]; then return 0; fi
  local force_python=0
  [ "${1:-}" = --python ] && force_python=1
  local dir="${CEL_SYSTEMD_DIR:-$HOME/.config/systemd/user}" bin="$HOME/.local/share/cel/bin/current/cel"
  local pair state="$HOME/.local/state/cel-disk-headroom"
  local -a found=()
  for pair in $DISK_UNITS; do
    [ -f "$dir/${pair%%:*}.service" ] && found+=("$pair")
  done
  [ "${#found[@]}" -gt 0 ] || return 0
  cel_box_units_writable || { c_err "disk timers: $(cel_box_units_refusal "their drop-ins")"; return 1; }
  local text=disk_unit_dropin
  if [ ! -x "$bin" ] && [ "$force_python" = 0 ]; then
    c_warn "disk timers keep their command: the runtime is not built yet ($bin)"
    return 0
  fi
  if [ "$force_python" = 1 ] || ! _disk_runtime_has_disk "$bin"; then
    # A rollback to a runtime from before `cel disk`: back to the Python
    # controller's installed wrapper, when the box still has it.
    if [ ! -x "$HOME/$DISK_PY_WRAPPER_REL" ]; then
      c_warn "the runtime at $bin has no cel disk and no Python controller is installed: disk timers keep their command"
      [ "$force_python" = 0 ]; return
    fi
    text=disk_unit_dropin_python
  fi
  mkdir -p "$state" || return 1
  (
    if ! flock -n 9; then
      c_err "a disk pass is running: the disk timers keep their command until the next cel setup"
      exit 1
    fi
    _disk_units_apply "$dir" "$text" "${found[@]}"
  ) 9>>"$state/lock"
}

_disk_sorts_after() ( LC_ALL=C; [[ "$1" > "$2" ]] ) # byte order, as systemd sorts drop-ins

_disk_units_apply() { # <unit dir> <text function> <unit:mode>...
  local dir="$1" text="$2"; shift 2
  local pair unit file later tmp i backup reload=0 failure=""
  local -a files=() texts=() changed=()
  for pair; do
    unit="${pair%%:*}"
    file="$dir/$unit.service.d/$DISK_DROPIN"
    if [ -L "$file" ] || { [ -e "$file" ] && ! _disk_dropin_ours "$file"; }; then
      c_err "conflicting drop-in, left as it is: $file"
      return 1
    fi
    # Local drop-ins and the ones the manager has loaded from elsewhere.
    for later in "$dir/$unit.service.d"/*.conf \
      $(have systemctl && systemctl --user show "$unit.service" --property=DropInPaths 2>/dev/null | sed -n 's/^DropInPaths=//p'); do
      [ -f "$later" ] && _disk_sorts_after "${later##*/}" "$DISK_DROPIN" || continue
      if _disk_sets_execstart "$later"; then
        c_err "a later drop-in overrides the controller's ExecStart: $later"
        return 1
      fi
    done
    files+=("$file"); texts+=("$("$text" "${pair#*:}")")
  done
  backup="$(mktemp -d)" || return 1
  for i in "${!files[@]}"; do
    file="${files[$i]}"
    printf '%s\n' "${texts[$i]}" | cmp -s - "$file" 2>/dev/null && continue
    if [ -e "$file" ]; then cp -p "$file" "$backup/$i" || { failure="cannot back up $file"; break; }; fi
    changed+=("$i")
    tmp=""
    # Only a temporary this write created is ever removed.
    if ! { mkdir -p "${file%/*}" && tmp="$(mktemp "$file.XXXXXX" 2>/dev/null)" \
        && printf '%s\n' "${texts[$i]}" > "$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$file"; }; then
      [ -n "$tmp" ] && rm -f "$tmp"
      failure="cannot write $file"; break
    fi
    reload=1
  done
  if [ -z "$failure" ] && [ "$reload" = 1 ] && have systemctl \
    && ! systemctl --user daemon-reload >/dev/null 2>&1; then
    failure="systemctl --user daemon-reload failed"
  fi
  if [ -z "$failure" ]; then
    rm -rf "$backup"
    [ "$reload" = 1 ] && c_ok "disk timers run $([ "$text" = disk_unit_dropin ] && echo 'cel disk <mode>' || echo 'the Python controller') ($dir/*.service.d/$DISK_DROPIN)"
    return 0
  fi
  local restored=1
  for i in "${changed[@]}"; do
    file="${files[$i]}"
    if [ -e "$backup/$i" ]; then cp -p "$backup/$i" "$file" || restored=0
    else rm -f "$file" || restored=0; fi
  done
  if have systemctl && ! systemctl --user daemon-reload >/dev/null 2>&1; then restored=0; fi
  if [ "$restored" = 1 ]; then
    rm -rf "$backup"
    c_err "disk timers: $failure; every drop-in restored as it was"
  else
    c_err "disk timers: $failure; rollback incomplete - the previous drop-ins are in $backup; stop the four cel-disk-* timers until they are restored"
  fi
  return 1
}

# THE DECIDE BRIDGE'S TIMER (lib/decide_bridge.sh): a oneshot service running
# `cel decide bridge tick` every minute. Installed by `cel setup` and every
# `cel update`; the pass itself is a no-op until the box config names a Focus
# Flow, so installing it changes nothing on a box without one. Written only
# when the text differs, and enabled only then: a timer the owner disabled
# stays disabled until the unit changes. One that could not be enabled is
# removed, so the next update tries again. Under the suite only a fixture
# unit dir (CEL_SYSTEMD_DIR) is touched. Only the installed plane writes them
# (lib/common.sh): from any other checkout a changed unit is left, and said.
DECIDE_BRIDGE_UNIT=cel-decide-bridge
decide_bridge_service_unit() {
  printf '%s\n' '# Managed by cel setup and cel update (lib/install.sh): the decide bridge.' \
    '[Unit]' 'Description=celestial decide bridge - one pass mirroring owner decisions into Focus Flow' \
    '[Service]' 'Type=oneshot' \
    "ExecStart=\"$(_disk_unit_escape "$CEL_ROOT/bin/cel")\" decide bridge tick" \
    'TimeoutStartSec=300' 'UMask=0077' \
    "Environment=\"PATH=$(_disk_unit_escape "$HOME/.local/bin:$CEL_ROOT/bin:$HOME/.local/share/mise/shims:/usr/local/bin:/usr/bin:/bin")\""
}
decide_bridge_timer_unit() {
  printf '%s\n' '# Managed by cel setup and cel update (lib/install.sh): the decide bridge, every minute.' \
    '[Unit]' 'Description=run the celestial decide bridge every minute' \
    '[Timer]' 'OnBootSec=1min' 'OnActiveSec=1min' 'OnUnitActiveSec=60s' 'AccuracySec=10s' \
    '[Install]' 'WantedBy=timers.target'
}
install_decide_bridge_units() {
  if [ -n "${CEL_TESTING:-}" ] && [ -z "${CEL_SYSTEMD_DIR:-}" ]; then return 0; fi
  have systemctl || return 0
  local dir="${CEL_SYSTEMD_DIR:-$HOME/.config/systemd/user}" u f tmp changed=0
  mkdir -p "$dir" || return 1
  for u in service timer; do
    f="$dir/$DECIDE_BRIDGE_UNIT.$u"
    "decide_bridge_${u}_unit" | cmp -s - "$f" 2>/dev/null && continue
    cel_box_units_writable \
      || { c_warn "decide bridge: $(cel_box_units_refusal "$DECIDE_BRIDGE_UNIT.$u")"; return 0; }
    tmp="$(mktemp "$f.XXXXXX")" || return 1
    if ! { "decide_bridge_${u}_unit" > "$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$f"; }; then
      rm -f "$tmp"; c_warn "decide bridge: cannot write $f"; return 1
    fi
    changed=1
  done
  [ "$changed" = 1 ] || return 0
  if ! systemctl --user daemon-reload >/dev/null 2>&1 \
    || ! systemctl --user enable --now "$DECIDE_BRIDGE_UNIT.timer" >/dev/null 2>&1; then
    rm -f "$dir/$DECIDE_BRIDGE_UNIT.timer"
    c_warn "decide bridge: its timer was not started - the next cel update tries again (systemctl --user status $DECIDE_BRIDGE_UNIT.timer)"
    return 1
  fi
  c_ok "decide bridge timer: every minute ($DECIDE_BRIDGE_UNIT.timer; a no-op until its URL and token are in ~/.local/share/cel/decide-bridge/)"
}

cmd_setup() {
  local agents="" preview=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --agents) [ $# -ge 2 ] && [ -n "$2" ] || { c_err "--agents requires a value"; return 2; }; agents="$2"; shift 2;;
      --preview-rex-log) preview=1; shift;;
      *) c_err "unknown setup option: $1"; return 2;;
    esac
  done
  # Prints what setup would write to the owner's Rex unit, and changes nothing else.
  if [ "$preview" = 1 ]; then
    # shellcheck source=lib/rex.sh
    . "${BASH_SOURCE[0]%/*}/rex.sh"
    rex_log_level_units --dry-run
    return
  fi
  install_base || return
  export PATH="$HOME/.local/bin:$HOME/.local/share/mise/shims:$HOME/.cargo/bin:$PATH"
  # THE RUST RUNTIME (docs/runtime.md): the compiler rust/rust-toolchain.toml
  # pins, through the rustup base_tools installed above, then this commit's
  # binaries - so a fresh box can run a ported command.
  setup_runtime || return
  install_decide_bridge_units || true
  # one private shim-check record for the whole run (lib/common.sh)
  shim_record_open || true
  install_agents "$agents" || return
  link_all || return
  herdr_integrations || return
  install_externals || return
  # after link_all: REA writes beside the plane's links, never under them
  install_npm_tools || return
  c_hd "Next"
  echo "    gh auth login && claude setup-token   # human-only steps"
  echo "    eval \"\$(cel shellenv)\"                 # add to your shell rc"
  # ONE PLACE SECRETS LIVE: three answers to "where do I put my key" is zero
  # answers, so setup, the workspace hint and the checker all name env.local.
  echo "    <workspace>/env.local                 # per-workspace secrets (gitignored);"
  echo "                                          # ~/.zshenv only for a box-wide credential"
  echo "    cel doctor                            # verify"
}
