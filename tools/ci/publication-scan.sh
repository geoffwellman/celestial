#!/usr/bin/env bash
# The publication and credential scans of a checkout, as CI runs them. Two workflows call this one script, so they
# cannot drift: the hygiene job of ci.yml (a pull request's head, or a push to main) and publication-scan.yml (a push to
# any other branch).
#
# A PULL REQUEST IS JUDGED ON ITS OWN ANCESTRY (base..head), a push on what it adds: to main, the commits since the tip
# it replaced; to any other branch, the branch's own commits (not on main), so a rebased or force-pushed branch is judged
# whole. The tree is then judged with the private vocabulary required, and gitleaks reads the whole history of every ref.
#
# Environment (set by the workflow): CEL_PRIVATE_PATTERNS, the repository secret, one regex per line - the scan refuses
# to run without it; PR_BASE, a pull request's base sha or empty; PUSH_BEFORE, a push's previous tip or empty; GIT_REF.
# RUNNER_TEMP is the runner's scratch folder. Needs a checkout with full history and every branch (fetch-depth: 0).
set -euo pipefail
umask 077

SCANNER_SHA256=551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb
PR_BASE="${PR_BASE:-}"
PUSH_BEFORE="${PUSH_BEFORE:-}"
GIT_REF="${GIT_REF:-}"

# The private vocabulary - workspace, product and employer names, real ticket prefixes - lives in a repository secret,
# one regex per line, and the scan REFUSES to run without it: generic checks alone let private names through.
printf '%s\n' "${CEL_PRIVATE_PATTERNS:-}" > "$RUNNER_TEMP/private-patterns.txt"

if [ -n "$PR_BASE" ]; then
  range="$PR_BASE..HEAD"
elif [ "$GIT_REF" != refs/heads/main ]; then
  range="origin/main..HEAD"
elif [ -n "$PUSH_BEFORE" ] && git cat-file -e "$PUSH_BEFORE^{commit}" 2>/dev/null; then
  range="$PUSH_BEFORE..HEAD"
else
  range=HEAD
fi
echo "hygiene history: $range"
python3 tools/release/hygiene.py --history "$range"
python3 tools/release/hygiene.py --require-private-patterns \
  --private-patterns "$RUNNER_TEMP/private-patterns.txt"

# The secret scanner, checksum-verified before it runs.
archive="$RUNNER_TEMP/gitleaks.tar.gz"
curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 \
  https://github.com/gitleaks/gitleaks/releases/download/v8.30.1/gitleaks_8.30.1_linux_x64.tar.gz \
  --output "$archive"
printf '%s  %s\n' "$SCANNER_SHA256" "$archive" | sha256sum --check --status
mkdir "$RUNNER_TEMP/gitleaks-bin"
tar -xzf "$archive" -C "$RUNNER_TEMP/gitleaks-bin" gitleaks
"$RUNNER_TEMP/gitleaks-bin/gitleaks" git --redact --log-opts="--all" .
