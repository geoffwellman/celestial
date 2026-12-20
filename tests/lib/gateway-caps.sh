# shellcheck shell=bash
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
# CAPABILITY DATA FOR A FIXTURE GATEWAY'S MODEL IDS. A box registers a published
# Claude or Codex id only with its data from omp's model cache (lib/gateway.sh,
# "capability data"); never bare. A fixture gateway that publishes ids gives
# them data the same way, through the writers' test seams: Pi's (what the Pi
# helper prints) and omp's Codex rows. omp's Claude rows are the fixture's own
# (CEL_OMP_CATALOG_FILE), as they always were.
gw_caps_seams() { # <dir> <id>... - writes and exports the seams, files in <dir>
  local d="$1"; shift
  jq -n '[$ARGS.positional[] | {id: ., name: ., api: (if startswith("claude-") then "anthropic-messages" else "openai-responses" end),
    contextWindow: 200000, maxTokens: 64000, reasoning: true, input: ["text", "image"],
    thinkingLevelMap: {off: null, minimal: null, low: "low", medium: "medium", high: "high", xhigh: null, max: null}}]' \
    --args "$@" >"$d/pi-capabilities.json"
  jq -n '[$ARGS.positional[] | select(startswith("claude-") | not)
    | {id: ., name: ., contextWindow: 200000, maxTokens: 64000, reasoning: true, input: ["text", "image"], thinking: {mode: "effort", efforts: ["low", "medium", "high"]}}]' \
    --args "$@" >"$d/omp-codex-capabilities.json"
  export CEL_PI_CODEX_CATALOG_FILE="$d/pi-capabilities.json" CEL_OMP_CODEX_CATALOG_FILE="$d/omp-codex-capabilities.json"
}
