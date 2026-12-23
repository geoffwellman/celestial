# shellcheck shell=bash
# THE DAYTONA KEY CHECK, once, for `cel doctor` and the Settings screen. The runtime (rust/crates/cel-sandbox/src/daytona.rs,
# key_of and key_in) takes a key from the environment first, then from the lifecycle unit's key file, where the last line
# setting the variable wins, one pair of quotes comes off, and an empty value leaves no key. This is that check, so the two
# callers cannot disagree about whether a key is there. It answers WHERE a key is and never prints its value.
[ -n "${_CEL_DAYTONA_KEYS:-}" ] && return 0
_CEL_DAYTONA_KEYS=1

daytona_key_file() { printf '%s' "${XDG_DATA_HOME:-$HOME/.local/share}/cel/sandbox/keys/lifecycle.env"; }

# <VAR> [key file] -> "the environment", the key file's path, or nothing when VAR holds no key. The file is read only to
# find whether it sets VAR to a non-empty value; the value stays in this function.
daytona_key_source() {
  local var="$1" kf="${2:-$(daytona_key_file)}" v
  if [ -n "${!var:-}" ]; then printf 'the environment'; return 0; fi
  [ -f "$kf" ] || return 0
  v="$(grep -E "^[[:space:]]*$var=" "$kf" | tail -n 1 || true)"
  [ -n "$v" ] || return 0
  v="${v#*=}"
  v="${v#"${v%%[![:space:]]*}"}"; v="${v%"${v##*[![:space:]]}"}"
  case "$v" in
    \"*\") v="${v#\"}"; v="${v%\"}" ;;
    \'*\') v="${v#\'}"; v="${v%\'}" ;;
  esac
  [ -z "$v" ] || printf '%s' "$kf"
}
