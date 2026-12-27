#!/bin/sh
# WHAT THE SUITE AND CEL'S OWN COMMANDS NEED OF THE SANDBOX IMAGE (docker/sandbox-base/Dockerfile), run inside it by
# tests/sandbox-image.test.sh: a line for each program that is missing, too old, or answers otherwise than the box's and CI's does.
# Nothing said, and 0, when all is there.   sandbox-image-needs.sh <least jq> <least node>
rc=0
bad() { echo "the sandbox image: $1"; rc=1; }
have() { command -v "$1" >/dev/null 2>&1; }

for c in awk bwrap cargo cc claude column curl flock gh git jq node npm numfmt pi pip ps python3 rustc setsid ssh ss tar tmux unzip \
    x86_64-linux-musl-gcc yq; do
  have "$c" || bad "no $c"
done

least() { # <program> <its version> <the least>
  have "$1" || return 0
  [ "$(printf '%s\n%s\n' "$3" "$2" | sort -V | head -n 1)" = "$3" ] || bad "$1 $2 is older than $3"
}
least jq "$(jq --version 2>/dev/null | sed 's/^jq-//')" "$1"
least node "$(node --version 2>/dev/null | sed 's/^v//')" "$2"
least gh "$(gh --version 2>/dev/null | sed -n 's/^gh version \([0-9.]*\).*/\1/p')" 2.90
least curl "$(curl --version 2>/dev/null | sed -n 's/^curl \([0-9.]*\).*/\1/p')" 7.55.0

# Debian's own awk, mawk, fails both
[ "$(echo 3006477106 | awk '{ printf "%d", $1 }')" = 3006477106 ] || bad "awk's %d stops at 2147483647: a size over 2 GB comes out wrong"
echo a12 | awk '!/[0-9]{2}/ { exit 1 }' || bad "awk knows no {2} in a pattern"
[ "$(locale charmap 2>/dev/null)" = UTF-8 ] || bad "no UTF-8 locale is set (LANG)"
exit "$rc"
