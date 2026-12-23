# shellcheck shell=bash
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/run.sh"
source "$CEL_ROOT/lib/subagents.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/gateway-caps.sh"
rt_fixture_install  # a lane's first turn reads its mail through `cel inbox` (Rust)

_ws() {
  T="$(mktemp -d)"; cp "$CEL_ROOT/tests/fixtures/ws-alpha/workspace.yaml" "$T/"
  mkdir -p "$T/repos/widget"
  _empty_roster "$T/bin"
}
# No fixture reads the live box's core/agent inventory. Tests that need a
# populated roster overwrite this executable or provide their own function.
_empty_roster() { # <bin dir> - an empty herdr roster, first on PATH
  mkdir -p "$1"
  cat > "$1/herdr" <<'SH'
#!/usr/bin/env bash
[ "$*" = 'agent list' ] || exit 1
printf '{"result":{"agents":[]}}\n'
SH
  chmod +x "$1/herdr"
  export PATH="$1:$PATH"
}

# cmd_run dies via die() (exit) on the failure paths below. assert_fails runs
# its argument as a plain function call in this same process, so a bare exit
# would kill the whole test invocation instead of being observed as a failing
# exit status. Route through a subshell to contain it.
_cmd_run_in_subshell() { ( cmd_run "$@" ); }

# An in-process herdr stub delegates the pane probes (and a refused
# start) to the isolated fake, which models a pane whose shell is slow to come
# up. Fast knobs keep the deadline cases quick; the stable-probe count stays 3.
_fake_pane() { PF_NOLOG=1 PF_DIR="${PF_DIR:-$T/pf}" "$CEL_ROOT/tests/lib/fake-herdr" "$@"; }
export CEL_PANE_READY_POLL_MS=5 CEL_PANE_READY_MS=3000 CEL_PANE_READY_STABLE=3

# Reviewer mode joins the caller's herdr view (tab "PR reviewer"), injects the
# reviewer role, and resolves a Claude model through the configured gateway.
_ws_review() { _ws; printf 'review:\n  runtime: claude\n  model: claude-opus-5-5\n' >> "$T/workspace.yaml"; }



# Reviews on Sol/Astra: a Codex-family id goes
# through the gateway's codex provider, never pi's own provider inference.
_reviewer_codex_fixture() {
  _reviewer_gateway_fixture
  cat >"$GWT/gwstub" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  ready) exit 0 ;;
  models) printf '%s\n' '{"data":[{"id":"claude-sonnet-5-5"},{"id":"gpt-6.1-sol"},{"id":"gpt-6-astra"}]}' ;;
esac
EOS
  chmod +x "$GWT/gwstub"
  printf '{}' >"$GWT/state/auth/codex-aaaaaa11-someone@example.invalid-plus.json"
}


# --- products -------------------------------------------------------------
# An orchestrator owns a PRODUCT: one or more repos. `bundle` is declared over
# widget+gadget, `lone` is undeclared and therefore implicit - and an implicit
# product must launch byte-for-byte the way a repo always has.
_ws_products() {
  T="$(mktemp -d)"; cp "$CEL_ROOT/tests/fixtures/ws-products/workspace.yaml" "$T/"
  mkdir -p "$T/repos/widget" "$T/repos/gadget" "$T/repos/lone"
  _empty_roster "$T/bin"
}

# --- solo mode ---------------------------------------------------------------
# A solo product's agent is still THE product's agent: same directory, alias,
# mailbox and role-file name (gc keys on role-orchestrator.md), so everything
# that finds "the product" still finds it. What changes is CEL_ROLE (the guard
# reads it) and the role body.
_ws_solo() { # <product> -> a products workspace with that product in solo mode
  _ws_products; source "$CEL_ROOT/lib/mode.sh"
  ( cd "$T" && cmd_mode "$1" solo --no-restart ) >/dev/null
}



# --- a product's lead ----------------------------------------------------------
# A product that opts in (lead: true) gets a standing lead: its own role,
# alias, mailbox and directory, carrying the product it holds the backlog of.
_ws_lead() { # a products workspace whose `bundle` has a lead
  _ws_products
  sed -i 's/^    orchestrator: auto$/    orchestrator: auto\n    lead: true/' "$T/workspace.yaml"
}

# --- core -----------------------------------------------------------------
# Core is BOX-LEVEL: it coordinates every workspace and therefore stands in
# none. No --workspace is resolved, no policy block is rendered, and its
# launch comes from agents.yaml `defaults.core`. The tests stub that default
# to a plain omp model so no gateway is consulted; the gateway route has its
# own tests below.
_core() {
  CORE="$(mktemp -d)/core"
  _empty_roster "${CORE%/core}/bin"
  _run_core_default() { case "$1" in runtime) echo omp ;; model) echo m/x ;; thinking) echo low ;; esac; }
}

# A BOX PUTS ITS OWN CORE ON ANOTHER RUNTIME through the `core:` block of its
# box config (keys runtime, model, thinking, via), read key by key over
# agents.yaml `defaults.core` - which every other box keeps. These use the
# real settings reader against an isolated config and gateway.
_core_box() { # <core: block for the box config, or "">
  _reviewer_gateway_fixture
  CORE="$(mktemp -d)/core"
  [ -z "$1" ] || printf '%s\n' "$1" >> "$CEL_CONFIG_FILE"
}
_core_box_clean() { rm -rf "${CORE%/core}"; _ws_gateway_clean; }
_CORE_ON_PI='core:
  runtime: pi
  model: ompgw-claude/claude-opus-5-5
  thinking: medium
  via: gateway'
# --- through the gateway --------------------------------------------------
# A profile that says `via: gateway` launches pi against the loopback gateway
# instead of a provider: the model is the gateway's `<provider>/<model>` id
# behind the `ompgw` provider, and the pane gets two env vars. pi sends no
# session identity of its own, so CEL_SESSION_ID is the only thing the
# gateway's balancer can pin an account by (SPIKE-gateway).
_ws_gateway() {
  _ws
  cat >>"$T/workspace.yaml" <<'YAML'
worker_profiles:
  gw: { runtime: pi, model: codex/gpt-5.5, via: gateway }
YAML
  _gw_state
}
_gw_state() { # an isolated gateway (state, stub, pi root) for the workspace in $T
  GWT_PREVIOUS_CEL_PI_AGENT_DIR_SET="${CEL_PI_AGENT_DIR+x}"
  GWT_PREVIOUS_CEL_PI_AGENT_DIR="${CEL_PI_AGENT_DIR:-}"
  GWT="$(mktemp -d)"; mkdir -p "$GWT/bin"
  # the published ids carry data, as a real box's omp cache gives them
  gw_caps_seams "$GWT" claude-fable-5 claude-haiku-5-5 claude-opus-5-5 claude-sonnet-4-5-20250929 claude-sonnet-4-6 \
    claude-sonnet-5-5 claude-sonnet-5-9 claude-sonnet-6-0 gpt-5.5 gpt-6-astra gpt-6.1-sol
  export CEL_PI_AGENT_DIR="$GWT/pi"
  export CEL_CONFIG_FILE="$GWT/config.yaml"
  printf 'gateway:\n  port: 8317\n' > "$CEL_CONFIG_FILE"
  # the accounts the preflight counts are the proxy's auth-dir files.
  export CEL_GATEWAY_STATE="$GWT/state"
  mkdir -p "$GWT/state/auth"
  printf '{}' > "$GWT/state/auth/codex-aaaaaa11-someone@example.invalid-plus.json"
  cat >"$GWT/gwstub" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  ready)  exit "${GW_STUB_DOWN:-0}" ;;
  models) printf '%s\n' '{"data":[{"id":"gpt-5.5","context_length":272000,"max_output_tokens":8192}]}' ;;
esac
EOS
  chmod +x "$GWT/gwstub"; export CEL_GATEWAY_STUB="$GWT/gwstub"
  PATH="$GWT/bin:$PATH"
}
_ws_gateway_clean() {
  rm -rf "$T" "$GWT"
  unset CEL_CONFIG_FILE CEL_GATEWAY_STUB CEL_GATEWAY_STATE CEL_PI_CODEX_CATALOG_FILE CEL_OMP_CODEX_CATALOG_FILE
  if [ -n "${GWT_PREVIOUS_CEL_PI_AGENT_DIR_SET:-}" ]; then
    export CEL_PI_AGENT_DIR="$GWT_PREVIOUS_CEL_PI_AGENT_DIR"
  else
    unset CEL_PI_AGENT_DIR
  fi
  unset GWT_PREVIOUS_CEL_PI_AGENT_DIR_SET GWT_PREVIOUS_CEL_PI_AGENT_DIR
}

_reviewer_gateway_fixture() {
  _ws_gateway
  _reviewer_gateway_stub
}
# THE GATEWAY A REVIEWER'S, A MEMBER'S OR A LEAD'S LAUNCH READS: its stub, key and
# account, in the current gateway state ($GWT, from _gw_state).
_reviewer_gateway_stub() {
  cat >"$GWT/gwstub" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  ready) exit 0 ;;
  models) printf '%s\n' '{"data":[{"id":"claude-opus-5-6"},{"id":"claude-opus-5-5"},{"id":"claude-sonnet-4-5-20250929"},{"id":"claude-sonnet-5-5"},{"id":"claude-sonnet-4-6"}]}' ;;
esac
EOS
  chmod +x "$GWT/gwstub"
  printf 'reviewer-test-api-key\n' >"$GWT/state/api-key"
  printf '{}' >"$GWT/state/auth/claude-aaaaaa11-someone@example.invalid.json"
}


# --- named pools (cel gateway pools --apply) --------------------------------
# A workspace on gateway Claude for every launch path: pi and omp profiles, a
# sonnet review block, and core (the shipped omp default). The gateway stub
# serves what a real one serves: bare and omp/ ids before pools are applied,
# and only <pool>/<id> after.
_pools_ws() {
  _ws
  cat >>"$T/workspace.yaml" <<'YAML'
worker_profiles:
  gpi: { runtime: pi, model: claude/claude-opus-5-5, via: gateway }
  gomp: { runtime: omp, model: anthropic/claude-opus-5-5, via: gateway }
review:
  model: sonnet
YAML
  _pools_gateway
}
# The gateway half of the pools fixture on its own, for a test whose workspace
# is built another way (a products workspace, say).
_pools_gateway() {
  _gw_state
  CORE="$(mktemp -d)/core"
  printf 'pools-test-api-key\n' >"$GWT/state/api-key"
  printf '{"type":"claude","account_uuid":"uuid-w","prefix":"omp"}' >"$GWT/state/auth/claude-11111111-w@example.com.json"
  printf '{"type":"claude","account_uuid":"uuid-p","prefix":"omp"}' >"$GWT/state/auth/claude-22222222-p@example.com.json"
  printf '  omp_include_all: true\n' >>"$CEL_CONFIG_FILE"
  cat >"$GWT/gwstub" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  ready) exit 0 ;;
  models)
    if [ -e "$CEL_GATEWAY_STATE/pools-applied.json" ]; then
      printf '%s\n' '{"data":[{"id":"work/claude-opus-5-6"},{"id":"personal/claude-opus-5-6"},{"id":"work/claude-opus-5-5"},{"id":"personal/claude-opus-5-5"},{"id":"work/claude-sonnet-5-5"},{"id":"personal/claude-sonnet-5-5"},{"id":"work/claude-haiku-5-5"},{"id":"personal/claude-haiku-5-5"},{"id":"work/claude-fable-5"},{"id":"personal/claude-fable-5"}]}'
    else
      printf '%s\n' '{"data":[{"id":"claude-opus-5-6"},{"id":"omp/claude-opus-5-6"},{"id":"claude-opus-5-5"},{"id":"omp/claude-opus-5-5"},{"id":"claude-sonnet-5-5"},{"id":"omp/claude-sonnet-5-5"}]}'
    fi ;;
esac
EOS
}
_pools_config() { # [default pool] - work and personal, one account each
  local w p; w="$(printf uuid-w | sha256sum | cut -c1-6)"; p="$(printf uuid-p | sha256sum | cut -c1-6)"
  cat >>"$CEL_CONFIG_FILE" <<EOF
  pools:
    work: { accounts: ["$w"] }
    personal: { accounts: ["$p"] }
EOF
  [ "${1-work}" = "" ] || printf '  default_pool: %s\n  default_overflow: personal\n' "${1-work}" >>"$CEL_CONFIG_FILE"
}
_pools_apply() { printf '{}' >"$GWT/state/pools-applied.json"; }
_pools_clean() { rm -rf "${CORE%/core}"; _ws_gateway_clean; }
_pools_launch() { # <what> [extra args] - one dry-run launch line
  case "$1" in
    core) ( cd /tmp && CEL_CORE_DIR="$CORE" cmd_run core --dry-run "${@:2}" 2>&1 ) ;;
    reviewer) ( cd "$T" && cmd_run reviewer --repo widget --pr 12 --dry-run "${@:2}" 2>&1 ) ;;
    *) ( cd "$T" && cmd_run orchestrator --repo widget --profile "$1" --dry-run "${@:2}" 2>&1 ) ;;
  esac
}






# --- omp subagent roles, once pools apply ------------------------------------
# An omp launch's subagents take their models from modelRoles in the box's omp
# config (CEL_OMP_AGENT_DIR here). Once pools apply, each omp launch carries a
# per-launch --config overlay naming those roles in the launch's pool, so no
# subagent bills a box-wide celgw/omp or native route. Before apply no overlay
# is written and the launch line is the one it was before pools existed.
_subagent_box() { # the box's omp roles, as the box ships them today
  mkdir -p "$GWT/omp"
  cat >"$GWT/omp/config.yml" <<'YAML'
modelRoles:
  default: celgw/omp/claude-opus-5-5
  task: celgw/omp/claude-haiku-5-5:auto
  tiny: celgw/omp/claude-haiku-5-5:auto
  plan: anthropic/claude-fable-5:auto
  smol: openai-codex/gpt-5.6-sol
  advisor: openai-codex/gpt-5.6-sol
YAML
  cat >"$GWT/catalog.json" <<'JSON'
[{"id":"claude-opus-5-5","name":"Opus 5.5","reasoning":true,"input":["text","image"],"contextWindow":200000,"maxTokens":64000,"thinking":{"mode":"anthropic-adaptive","efforts":["low","medium","high"]}},
{"id":"claude-sonnet-5-5","name":"Sonnet 5.5","reasoning":true,"input":["text","image"],"contextWindow":200000,"maxTokens":64000,"thinking":{"mode":"anthropic-adaptive","efforts":["low","medium","high"]}},
{"id":"claude-haiku-5-5","name":"Haiku 5.5","reasoning":false,"input":["text","image"],"contextWindow":200000,"maxTokens":8192},
{"id":"claude-fable-5","name":"Fable 5","reasoning":true,"input":["text","image"],"contextWindow":200000,"maxTokens":64000,"thinking":{"mode":"anthropic-adaptive","efforts":["low","medium","high"]}}]
JSON
  export CEL_OMP_AGENT_DIR="$GWT/omp" CEL_REX_STATE="$GWT/rex" CEL_OMP_CATALOG_FILE="$GWT/catalog.json"
  _subagent_gateway
}
_subagent_clean() { unset CEL_OMP_AGENT_DIR CEL_REX_STATE CEL_OMP_CATALOG_FILE SUBAGENT_UNSERVED; _pools_clean; }
# The gateway as the box serves it: before pools only bare and omp/ ids; once
# applied, the pooled Claude ids the roles name. SUBAGENT_UNSERVED names one
# pooled id the pool does not serve (the refusal test).
_subagent_gateway() {
  cat >"$GWT/gwstub" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  ready) exit 0 ;;
  models)
    if [ -e "$CEL_GATEWAY_STATE/pools-applied.json" ]; then
      ids=""
      for m in work/claude-opus-5-5 work/claude-sonnet-5-5 work/claude-haiku-5-5 work/claude-fable-5 personal/claude-opus-5-5 personal/claude-haiku-5-5 personal/claude-fable-5; do
        [ "$m" = "${SUBAGENT_UNSERVED:-}" ] || ids+="{\"id\":\"$m\"},"
      done
      printf '{"data":[%s]}\n' "${ids%,}"
    else
      printf '%s\n' '{"data":[{"id":"claude-opus-5-5"},{"id":"omp/claude-opus-5-5"},{"id":"claude-sonnet-5-5"},{"id":"omp/claude-sonnet-5-5"}]}'
    fi ;;
esac
EOS
  chmod +x "$GWT/gwstub"
}
# A herdr that answers the probes a launch makes and starts nothing, so a real
# (not dry) launch runs to its agent start and writes what it writes.
_subagent_herdr() {
  herdr() {
    printf '%s\n' "$*" >>"$T/herdr.log"
    case "$1 $2" in
      "agent list") printf '{"result":{"agents":[]}}' ;;
      "tab list") printf '{"result":{"tabs":[]}}' ;;
      "tab create"|"workspace create") printf '{"result":{"workspace_id":"w1","root_pane":{"pane_id":"w1:p1"}}}' ;;
      "pane get"|"pane process-info") _fake_pane "$@" ;;
    esac
  }
}
_subagent_launch() { # <profile>: a real orchestrator launch; its output in $T/launch.out
  : >"$T/herdr.log"
  ( cd "$T" && cmd_run orchestrator --repo widget --profile "$1" ) >"$T/launch.out" 2>&1
}
_subagent_overlays() { ls "$CEL_REX_STATE"/*.subagents.yml 2>/dev/null || true; }













# The omp orchestrator through the gateway. The model is the
# gateway's per-account-PREFIXED id behind omp's `celgw` provider, the profile's
# thinking level rides unchanged, and the pane's agent dir is pinned to omp's
# own so a pi PI_CODING_AGENT_DIR in the pane cannot redirect omp's models.yml.
_ws_omp_gateway() { # [omp_exclude]
  _ws_gateway
  cat >>"$T/workspace.yaml" <<'YAML'
  ompgw: { runtime: omp, model: anthropic/claude-opus-5-5, thinking: low, via: gateway }
YAML
  cat >"$GWT/gwstub" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  ready) exit 0 ;;
  models) printf '%s\n' '{"data":[{"id":"claude-opus-5-5"},{"id":"omp/claude-opus-5-5"}]}' ;;
esac
EOS
  chmod +x "$GWT/gwstub"
  printf 'omp-gw-test-value\n' >"$GWT/state/api-key"
  printf '{"type":"claude","email":"me@personal.invalid"}' >"$GWT/state/auth/claude-11111111-me@personal.invalid.json"
  printf '{"type":"claude","email":"pool@example.invalid","prefix":"omp"}' >"$GWT/state/auth/claude-22222222-pool@example.invalid.json"
  [ -z "${1:-}" ] || printf '  omp_exclude: %s\n' "$1" >>"$CEL_CONFIG_FILE"
  export CEL_OMP_AGENT_DIR="$GWT/omp"
}
_ws_omp_gateway_clean() { unset CEL_OMP_AGENT_DIR; _ws_gateway_clean; }









# A LIVE AGENT IN THE PRODUCT'S CWD IS AN ORCHESTRATOR, NAMED OR NOT.
# herdr can clear an agent's name on restart; every surface resolves an
# orchestrator by its roster alias, so an unnamed live one reads as dead and
# would get a second started on top of it. The refusal is here, at the one
# door that starts them.
_run_stub_roster() { # <cwd> <name|->
  mkdir -p "$T/bin"
  cat >"$T/bin/herdr" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in
  "agent list") printf '%s\n' '{"result":{"agents":[{"name":$([ "$2" = "-" ] && printf null || printf '"%s"' "$2"),"agent_status":"idle","pane_id":"wQ:p1","cwd":"$1"}]}}' ;;
  *) printf '{}\n' ;;
esac
EOF
  chmod +x "$T/bin/herdr"
  PATH="$T/bin:$PATH"
}


# ONE LOGIN RUNS A PRODUCT (products[].home). On a teammate's login the
# product's agent - main or lane - is refused with the reason and the way
# out, a dry run included; --force says "I mean it".
_ws_home() { # <me|-> -> bundle's home is sam; this login's me: as given
  _ws_solo bundle
  yq -y '.people = [{id: "sam", login: "sam-example"}, {id: "jo", login: "jo-example"}]
    | (.products[] | select(.name == "bundle") | .home) = "sam"' "$T/workspace.yaml" > "$T/w" \
    && mv "$T/w" "$T/workspace.yaml"
  [ "$1" = - ] || printf 'me: %s\n' "$1" > "$T/workspace.local.yaml"
}

# ---------------------------------------------------- the reviewer registry
# A reviewer started by `cel agent start reviewer --repo r --pr n` gets a registry
# row; without it no sweep could see a finished reviewer's idle pane. The row
# is what makes the reviewer collectable; `cel gc` reads it.
_reviewers_fixture() { export CEL_REVIEWERS_STATE="$T/reviewers.json"; }





# `cel gc` as a user runs it. Its herdr knows no workspace and no pane (the
# fixtures' herdr executables answer for agents), and its gh answers nothing.
_run_gc() {
  local d="$T/gc-bin" real
  real="$(type -P herdr)"
  mkdir -p "$d"
  cat > "$d/herdr" <<SH
#!/usr/bin/env bash
case "\$1 \$2" in
  "workspace list") printf '{"result":{"workspaces":[]}}' ;;
  "pane list") printf '{"result":{"panes":[]}}' ;;
  *) exec $(printf '%q' "$real") "\$@" ;;
esac
SH
  printf '#!/bin/sh\nexit 1\n' > "$d/gh"
  chmod +x "$d/herdr" "$d/gh"
  PATH="$d:$PATH" "$CEL_ROOT/bin/cel" gc >/dev/null 2>&1
}

# A corrupt registry rebuilt by `cel gc` keeps each live reviewer's
# workspace when its process proves it (CEL_WORKSPACE in the environ of the
# pane's foreground process). Workspace B, holding the same repo and asking
# for the same PR, is refused - it neither reuses nor re-records A's
# reviewer. Unproven, the rebuilt row is nobody's and B is refused all the same.
_reviewers_two_ws_rebuild() { # <proven 0|1> -> T (workspace A), RW_B (workspace B)
  _ws_review; _reviewers_fixture
  . "$CEL_ROOT/lib/registry.sh"
  RW_B="$(mktemp -d)"; cp "$T/workspace.yaml" "$RW_B/"; mkdir -p "$RW_B/repos/widget"
  export CEL_REGISTRY="$T/registry.yaml" CEL_REVIEW_DIR="$T/reviews" CEL_PROC_DIR="$T/proc"
  registry_add alpha "$T" ""; registry_add beta "$RW_B" ""
  local co="$T/reviews/widget-pr-12"; mkdir -p "$co" "$T/proc/4242"
  printf 'CEL_ROLE=reviewer\0CEL_WORKSPACE=%s\0HERDR_PANE_ID=wA:p1\0' "$T" > "$T/proc/4242/environ"
  local info='{}'
  [ "$1" = 0 ] || info='{"result":{"process_info":{"pane_id":"wA:p1","foreground_processes":[{"pid":4242}]}}}'
  cat > "$T/bin/herdr" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in
  "agent list") printf '%s\n' '{"result":{"agents":[{"name":"widget-pr-12-review","agent_status":"idle","pane_id":"wA:p1","cwd":"$co"}]}}' ;;
  "pane process-info") printf '%s\n' '$info' ;;
  *) printf '{}\n' ;;
esac
EOF
  chmod +x "$T/bin/herdr"
  printf 'not json' > "$CEL_REVIEWERS_STATE"
  _run_gc
}







# A Rex reviewer of widget#12 recorded in the registry whose runtime died
# (its pid an exited process's), and a Rex that says of its terminal
# <terminal>: gone (no session), finished (still shown, holding only the
# finished program, as a restarted server restores it), running (a program
# runs there) or silent (Rex does not answer).
_rv_dead_rex_reviewer() { # <gone|finished|running|silent>
  _reviewer_gateway_fixture; _reviewers_fixture
  printf 'review:\n  runtime: claude\n  model: claude-opus-5-5\n' >> "$T/workspace.yaml"
  . "$CEL_ROOT/lib/registry.sh"
  export CEL_REGISTRY="$T/registry.yaml"; registry_add alpha "$T" ""
  export CEL_REX_STATE="$T/rex" CEL_GC_RETIRE_STATE="$T/retire.json" CEL_REX_BIN="$T/bin/rex"
  mkdir -m 700 "$CEL_REX_STATE"
  local block='{"session_id":"widget-review","windows":[{"window_id":"w","layers":[{"blocks":[{"block_id":"terminal"}]}]}]}' process
  case "$1" in
    gone) printf '#!/bin/sh\ncase "$*" in *"ls --json"*) echo %s ;; *) exit 1 ;; esac\n' "'{\"sessions\":[]}'" > "$CEL_REX_BIN" ;;
    silent) printf '#!/bin/sh\nexit 1\n' > "$CEL_REX_BIN" ;;
    *) [ "$1" = finished ] && process='{"last_exit":{"exit_code":0}}' || process='{"child":{"pid":1},"foreground":{"pid":1},"last_exit":null}'
      printf '#!/bin/sh\ncase "$*" in *"session inspect widget-review"*) echo %s ;; *"block call process"*) echo %s ;; *) exit 1 ;; esac\n' \
        "'$block'" "'$process'" > "$CEL_REX_BIN" ;;
  esac
  chmod +x "$CEL_REX_BIN"
  local dead
  RV_RECEIPT="$T/rex/widget-pr-12-review.json"
  bash -c 'exit 0' & dead=$!; wait "$dead"
  jq -n --arg ws "$T" --argjson pid "$dead" \
    '{name:"widget-pr-12-review",agent:"pi",cwd:($ws+"/repos/widget"),role:"reviewer",workspace:$ws,repo:"widget",pr:"12",
      pane_id:"rex/widget-review/terminal",backend:"rex",rex_session:"widget-review",rex_block:"terminal",
      pid:$pid,pid_start:"1",agent_status:"idle"}' > "$RV_RECEIPT"
  chmod 600 "$RV_RECEIPT"
  reviewers_record "$T" widget 12 rex/widget-review/terminal widget-pr-12-review
  reviewers_write "$(reviewers_rows | jq 'map(.backend="rex")')"
}





# ------------------------------------------- the reviewer reads the PR's tree
# A reviewer gets a detached checkout AT THE PR'S HEAD, of its own - never the
# orchestrator's checkout, which may sit far behind `main` and bear no
# relationship to the pull request.
_ws_pr_fixture() { # -> origin with main at $BASE_SHA and refs/pull/12/head at $HEAD_SHA
  _reviewer_gateway_fixture
  printf 'review:\n  runtime: claude\n  model: claude-opus-5-5\n' >> "$T/workspace.yaml"
  export CEL_REVIEWERS_STATE="$T/reviewers.json" CEL_REVIEW_DIR="$T/reviews"
  export HERDR_WORKSPACE_ID=w1 HERDR_LOG="$T/herdr.log"
  : > "$HERDR_LOG"
  local g=(git -c user.email=t@t -c user.name=t)
  ORIGIN="$T/origin"; mkdir -p "$ORIGIN"
  git -C "$ORIGIN" init -q -b main
  "${g[@]}" -C "$ORIGIN" commit -q --allow-empty -m base
  BASE_SHA="$(git -C "$ORIGIN" rev-parse HEAD)"
  git -C "$ORIGIN" checkout -q -b pr-head
  "${g[@]}" -C "$ORIGIN" commit -q --allow-empty -m 'the change under review'
  HEAD_SHA="$(git -C "$ORIGIN" rev-parse HEAD)"
  git -C "$ORIGIN" update-ref refs/pull/12/head "$HEAD_SHA"
  git -C "$ORIGIN" checkout -q main
  rm -rf "$T/repos/widget"
  git clone -q "$ORIGIN" "$T/repos/widget"
  herdr() {
    printf '%s\n' "$*" >> "$HERDR_LOG"
    case "$1 $2" in
      "agent list") printf '{"result":{"agents":[]}}' ;;
      "tab list") printf '{"result":{"tabs":[]}}' ;;
      "tab create") printf '{"result":{"root_pane":{"pane_id":"w1:p9"}}}' ;;
      "pane get"|"pane process-info") _fake_pane "$@" ;;
      "agent start") _fake_pane "$@" ;;
      *) : ;;
    esac
  }
  gh() {
    case "$*" in
      *"pr view"*) jq -n --arg h "$HEAD_SHA" '{number:12, state:"OPEN", headRefOid:$h, baseRefName:"main"}' ;;
      *) return 1 ;;
    esac
  }
}













# ---- panes act as the workspace's GitHub account ------------------
_gh_acct_setup() { # <user> adds GitHub auth to existing T
  printf 'github:\n  user: %s\n' "$1" >> "$T/workspace.yaml"
  mkdir -p "$T/bin"; GH_LOG="$T/gh.log"; : > "$GH_LOG"; export GH_LOG
  cat > "$T/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s|GH_TOKEN=%s\n' "$*" "${GH_TOKEN-<unset>}" >> "$GH_LOG"
if [ "$1 $2" = "auth token" ]; then
  case "$4" in acct-a) echo tok-a ;; acct-b) echo tok-b ;; *) echo "not logged in: $4" >&2; exit 1 ;; esac
  exit 0
fi
[ "$1 $2" = "pr view" ] && echo '{"number":12,"state":"OPEN","headRefOid":"abc123","baseRefName":"main"}'
exit 0
SH
  chmod +x "$T/bin/gh"; export PATH="$T/bin:$PATH"
}
_ws_gh_acct() { # <user>
  _ws; printf 'review:\n  runtime: omp\n  model: gpt-5.6-sol\n' >> "$T/workspace.yaml"
  _gh_acct_setup "$1"
}

# ---- a helper starts with a clean environment ------------------------------
# A reviewer pane once inherited CLOUDFLARE_API_TOKEN and other owner secrets
# from the shell that launched it. Reviewers and team members now start with
# every inherited variable whose NAME looks like a credential removed, except
# what their own launch line sets and the provider key their profile needs.
# Every value below is a fixture, never a real credential, and no test prints
# an environment: the stand-in runtime records only the variables it is told.
_caller_secrets() { export CLOUDFLARE_API_TOKEN=fixture-cloudflare FOO_TOKEN=fixture-foo AWS_ACCESS_KEY_ID=fixture-aws; }
_caller_secrets_clean() { unset CLOUDFLARE_API_TOKEN FOO_TOKEN AWS_ACCESS_KEY_ID; }
_PROBED="CLOUDFLARE_API_TOKEN FOO_TOKEN AWS_ACCESS_KEY_ID OMP_GATEWAY_TOKEN CEL_SESSION_ID"
_probe_runtime() { # <out-file> <var...>: $T/probe, a runtime stand-in recording only those variables
  local out="$1"; shift
  cat > "$T/probe" <<EOF
#!/usr/bin/env bash
for n in $*; do printf '%s=%s;' "\$n" "\${!n-<unset>}"; done > '$out'
EOF
  chmod +x "$T/probe"
}
_expect_probe() { # NAME=value|NAME=<unset> ... -> what _probe_runtime records for them
  local kv; for kv in "$@"; do printf '%s;' "$kv"; done
}
# A REVIEWER'S GIT IS PINNED AT LAUNCH: the git variables that name a program,
# a repository or config are dropped whatever the pane carries, the pager is
# cat, and config from the environment (command-line scope, above any
# repository's own) refuses a bare repository found by walking up from the
# cwd - a PR can commit one, with a config that runs programs - and turns off
# fsmonitor. A member's launch is unchanged.
_RV_GIT_PROBED="GIT_EXTERNAL_DIFF GIT_SSH GIT_SSH_COMMAND GIT_PROXY_COMMAND GIT_EXEC_PATH GIT_DIR GIT_WORK_TREE GIT_NAMESPACE GIT_CONFIG_PARAMETERS GIT_CONFIG GIT_PAGER PAGER GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_KEY_1 GIT_CONFIG_VALUE_1 GIT_CONFIG_KEY_2 GIT_CONFIG_VALUE_2"


# ------------------------------------------------------------ pane labels
# The agent name is sanitised and cut to 32 characters, which reads
# badly in the sidebar; every pane the plane starts also gets a free-text label.
_label_len() { LC_ALL=C.UTF-8 awk '{print length($0)}' <<<"$1"; }
_label_herdr() { # stub herdr that records argv; FAIL_RENAME makes rename fail
  export HERDR_LOG="$T/herdr.log"; : > "$HERDR_LOG"
  herdr() {
    printf '%s\n' "$*" >> "$HERDR_LOG"
    case "$1 $2" in
      "agent list") printf '{"result":{"agents":[]}}' ;;
      "workspace create"|"worktree create") printf '{"result":{"workspace_id":"w7","pane_id":"w7:p1"}}' ;;
      "pane rename"|"tab rename") [ -z "${FAIL_RENAME:-}" ] ;;
      "pane get"|"pane process-info") _fake_pane "$@" ;;
      "tab list") printf '{"result":{"tabs":[]}}' ;;
      "tab create") printf '{"result":{"root_pane":{"pane_id":"w1:p9"}}}' ;;
      *) : ;;
    esac
  }
}
_label_check() { # <expected-label>
  local n; n="$(grep -c '^pane rename' "$HERDR_LOG" || true)"
  assert_eq "$n" 1
  assert_contains "$(grep '^pane rename' "$HERDR_LOG")" "$1"
  local r s; r="$(grep -n '^pane rename' "$HERDR_LOG" | cut -d: -f1)"
  s="$(grep -n '^agent start' "$HERDR_LOG" | cut -d: -f1)"
  [ "$r" -lt "$s" ] || { echo "rename after agent start"; return 1; }
  # ...and its tab carries the same text, except a reviewer's,
  # which keeps "PR reviewer".
  if [ -n "${2:-}" ]; then
    assert_eq "$(grep -c '^tab rename' "$HERDR_LOG" || true)" 0
  else
    assert_eq "$(grep -c '^tab rename' "$HERDR_LOG" || true)" 1
    assert_contains "$(grep '^tab rename' "$HERDR_LOG")" "tab rename w7:t1 $1"
  fi
}



# ---------------------------------------------------------------------------
# A PANE IS TYPED INTO ONLY ONCE ITS SHELL OWNS THE FOREGROUND.
# Typing into a pane whose shell is still reading its rc files leaves the
# launch line unsubmitted and the pane agent_pane_busy. These
# cases drive the launcher against an isolated fake herdr whose shell is slow,
# swapped, or absent, and read the outcome from what herdr was actually asked.
_pf_calls() { grep -c "^$1" "$HERDR_LOG" || true; }
_pf_reviewer() { # run the reviewer launch with fake knobs; leaves $out and $rc
  out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 2>&1)" && rc=0 || rc=$?
}
_pf_no_launch() { # nothing typed, nothing started, nothing recorded
  assert_eq "$(_pf_calls 'pane send-text')" 0
  assert_eq "$(_pf_calls 'agent start')" 0
  assert_fails reviewers_find "$T" widget 12
}
_pf_clean() { reviewer_checkout_release widget 12 2>/dev/null; rm -rf "$T"; }









# The real CLI against the fake as an executable on PATH: the non-reviewer
# roles share the one gate, and a restart re-enters the same shell.
_pf_cli_fixture() {
  _ws; mkdir -p "$T/bin"; cp "$CEL_ROOT/tests/lib/fake-herdr" "$T/bin/herdr"
  export HERDR_LOG="$T/herdr.log" PF_DIR="$T/pf" PATH="$T/bin:$PATH"; : > "$HERDR_LOG"
}


# An omp process that STARTS on a non-gateway provider (Codex) can later switch
# to a configured celgw model. The pane therefore needs the gateway client key
# and its own session identity at launch whatever the starting model is: the
# launch environment is the only place omp reads them, and a running process
# cannot be handed them afterwards. Stub boundary: a real loopback HTTP server
# that answers 200 to the box's key and 401 to anything else, probed from the
# environment the launch line actually produces.
_omp_native_auth_stub() { # <state-dir> -> sets STUB_PORT, STUB_PID
  local d="$1"
  cat >"$d/stub.py" <<'PY'
import http.server, sys
key = open(sys.argv[1]).read().strip()
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        ok = self.headers.get("Authorization", "") == "Bearer " + key
        self.send_response(200 if ok else 401); self.end_headers()
    def log_message(self, *a): pass
s = http.server.HTTPServer(("127.0.0.1", 0), H)
open(sys.argv[2], "w").write(str(s.server_port))
s.serve_forever()
PY
  python3 "$d/stub.py" "$d/state/api-key" "$d/port" & STUB_PID=$!
  local i=0; while [ ! -s "$d/port" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i+1)); done
  STUB_PORT="$(cat "$d/port")"
}

_omp_native_launch_probe() { export HERDR_LOG="$T/herdr.log"; : >"$HERDR_LOG" # runs a native-omp solo-agent launch; prints "<http>|<session>|<dir>"
  local typed_prefix=""
  herdr() {
    printf '%s\n' "$*" >> "$HERDR_LOG"
    case "$1 $2" in
      "agent list") printf '{"result":{"agents":[]}}' ;;
      "workspace create"|"worktree create") printf '{"result":{"workspace_id":"w7","pane_id":"w7:p1"}}' ;;
      "tab list") printf '{"result":{"tabs":[]}}' ;;
      "tab create") printf '{"result":{"root_pane":{"pane_id":"w1:p9"}}}' ;;
      "pane get"|"pane process-info") _fake_pane "$@" ;;
      "pane send-text") typed_prefix="$4" ;;
      "agent start")
        bash -c "$typed_prefix sh -c 'curl -s -o /dev/null -w \"%{http_code}\" -H \"Authorization: Bearer \${OMP_GATEWAY_TOKEN:-}\" http://127.0.0.1:$STUB_PORT/v1/models; printf \"|%s|%s\" \"\${CEL_SESSION_ID:-}\" \"\${PI_CODING_AGENT_DIR:-}\"'" > "$T/agent-env"
        ;;
      *) : ;;
    esac
  }
  ( cd "$T" && cmd_run orchestrator --repo widget --profile codexomp ) >/dev/null 2>&1
  cat "$T/agent-env" 2>/dev/null
}








_lane_model_setup() {
  _ws_solo bundle
  mkdir -p "$T/.cel/solo/bundle/lane-ui"
  printf 'claude-lane\n' > "$T/.cel/solo/bundle/lane-ui/launch-profile"
  profile_resolve() { PROFILE_RUNTIME=claude; PROFILE_MODEL=claude-opus-5-5; PROFILE_THINKING=medium; [ "$2" != bad ] || PROFILE_VETO=vetoed; }
  _run_agent_start() { :; }; _run_mark_launch() { :; }; pane_label_set() { :; }; tab_label_set() { :; }
  herdr() { printf '{"result":{"workspace_id":"w9","pane_id":"w9:p1","agents":[]}}\n'; }
}





# A NEW LANE IS A FOLDER CLAUDE CODE HAS NEVER SEEN. Its folder-trust prompt
# defaults to "No, exit", so the first stray keystroke ended the lane. The
# launch records trust where Claude Code itself reads it (projects[<dir>]
# .hasTrustDialogAccepted in ${CLAUDE_CONFIG_DIR:-$HOME}/.claude.json), for
# the lane's own directory only, before the agent starts - and leaves every
# other byte of meaning in that file alone.
_lane_claude_config() { # -> CLAUDE_CONFIG_DIR under $T, and $T/bin on PATH
  export CLAUDE_CONFIG_DIR="$T/claude-config"; mkdir -p "$CLAUDE_CONFIG_DIR" "$T/bin"
  PATH="$T/bin:$PATH"
}
_lane_dirs() { # -> the lane's directory as given and as resolved, one per line, unique
  local d="$T/.cel/solo/bundle/lane-ui"
  { printf '%s\n' "$d"; (cd "$d" && pwd -P); } | sort -u
}






# ------------------------------------------------ the box agent budget, reviewers
# A NEW reviewer is admitted against the box-wide helper budget; at the limit
# it is refused before any checkout or pane exists. Product agents beside it
# are never counted.
_roster_of() { # <n> [products] -> a roster of n idle helpers (reviewers) and that many product agents
  jq -cn --argjson n "$1" --argjson p "${2:-0}" '{result:{agents:(
    [range($n) | {name:("a\(.)-pr-\(.)-review"), pane_id:("w2:p\(.)"), cwd:"/elsewhere", agent_status:"idle"}]
    + [range($p) | {name:("p\(.)-orch"), pane_id:("w3:p\(.)"), cwd:"/elsewhere", agent_status:"idle"}])}}'
}

# THE POLICY PICKS THE EXTRA REVIEWERS: a plain `cel agent start reviewer` starts the
# plain reviewer and every extra one whose paths match a file the PR touches,
# and says which and why; one whose paths match nothing is not started.
_ws_extra_policy() {
  cat >> "$T/workspace.yaml" <<'YAML'
  extra:
    - focus: security
      paths: ['lib/auth/**', '**/*token*']
    - focus: db-migration
      paths: ['migrations/**']
YAML
}


# ------------------------------------------- team members: cel agent start member
# `cel agent start member` is cel team add's launcher. It starts nothing without the
# one-time token cel team add writes, spends it, launches the member row's
# exact identity and confirms the native agent before it says so.
_team_fixture() { # <role> -> $T workspace, team "login", member $ALIAS reserved; $BASE_SHA
  local role="${1:-builder}"
  _ws
  export CEL_REX_STATE="$T/rex" CEL_CONFIG_FILE="$T/config.yaml" CLAUDE_CONFIG_DIR="$T/claude"
  export HERDR_WORKSPACE_ID=w1 HERDR_LOG="$T/herdr.log" CEL_MEMBER_CONFIRM_MS=300
  mkdir -p "$T/rex" "$T/claude"; : > "$HERDR_LOG"
  local g=(git -c user.email=t@t -c user.name=t)
  ORIGIN="$T/origin"; mkdir -p "$ORIGIN"
  git -C "$ORIGIN" init -q -b main
  "${g[@]}" -C "$ORIGIN" commit -q --allow-empty -m base
  BASE_SHA="$(git -C "$ORIGIN" rev-parse HEAD)"
  "${g[@]}" -C "$ORIGIN" commit -q --allow-empty -m 'main moved on'
  rm -rf "$T/repos/widget"; git clone -q "$ORIGIN" "$T/repos/widget"
  ALIAS="widget-login-$role"; TD="$T/.cel/teams/login"
  mkdir -p "$TD/members" "$TD/launch"
  local branch="" wt="" base=""
  if [ "$role" = builder ]; then branch="team/login/builder"; wt="$TD/wt/$ALIAS"; base="$BASE_SHA"; fi
  jq -n --arg a "$ALIAS" --arg r "$role" --arg b "$branch" --arg w "$wt" --arg s "$base" \
    '{feature:"login", product:"widget", workspace:"alpha", lead:"widget-orch", repos:["widget"], state:"open",
      members:[{alias:$a, role:$r, focus:"backend", repo:"widget", branch:$b, worktree:$w, base_sha:$s,
                owns:["src/**"], state:"reserved", model:"", created:"2026-11-08T00:00:00Z"}]}' > "$TD/team.json"
  printf '# Scope packet for %s\nBuild the login backend.\n' "$ALIAS" > "$TD/members/$ALIAS.md"
  _team_token
  printf '[]' > "$T/started.json"
  _team_fixture_herdr
}
# herdr: the roster shows what `agent start` started, in the pane it was given.
_team_fixture_herdr() {
  herdr() {
    printf '%s\n' "$*" >> "$HERDR_LOG"
    case "$1 $2" in
      "agent list")
        [ ! -f "$T/herdr-down" ] || return 1
        jq -c '{result:{agents:.}}' "$T/started.json" ;;
      "tab list") printf '{"result":{"tabs":[]}}' ;;
      "tab create") printf '{"result":{"root_pane":{"pane_id":"w1:p9"}}}' ;;
      "pane get"|"pane process-info") _fake_pane "$@" ;;
      "agent start")
        _fake_pane "$@" || return 1
        if [ -z "${TEAM_NO_SHOW:-}" ]; then
          jq -c --arg n "$3" --arg p "$7" '. + [{name:$n, pane_id:$p, cwd:"x", agent_status:"idle"}]' \
            "$T/started.json" > "$T/started.tmp" && mv "$T/started.tmp" "$T/started.json"
        fi ;;
      *) : ;;
    esac
  }
}
_team_token() { # a fresh valid token for $ALIAS
  (umask 077; printf '%s\n' "0123456789abcdef0123456789abcdef" > "$TD/launch/$ALIAS.token")
  chmod 600 "$TD/launch/$ALIAS.token"
}
_member_run() { (cd "$T" && cmd_run member --team login --member "$ALIAS") 2>&1; }

# The team fixture's herdr, also running the typed line against $T/probe.
_member_probe_herdr() {
  herdr() {
    printf '%s\n' "$*" >> "$HERDR_LOG"
    case "$1 $2" in
      "agent list") jq -c '{result:{agents:.}}' "$T/started.json" ;;
      "tab list") printf '{"result":{"tabs":[]}}' ;;
      "tab create") printf '{"result":{"root_pane":{"pane_id":"w1:p9"}}}' ;;
      "pane get"|"pane process-info") _fake_pane "$@" ;;
      "pane send-text") MEMBER_TYPED="$4" ;;
      "agent start")
        _fake_pane "$@" || return 1
        bash -c "$MEMBER_TYPED $T/probe"
        jq -c --arg n "$3" --arg p "$7" '. + [{name:$n, pane_id:$p, cwd:"x", agent_status:"idle"}]' \
          "$T/started.json" > "$T/started.tmp" && mv "$T/started.tmp" "$T/started.json" ;;
      *) : ;;
    esac
  }
}


# ---------------------------------------------- member_retire: the exact pane
_retire_fixture() { # $ALIAS live in w1:p9, its process carrying <env...> (@T@ = the workspace)
  _team_fixture builder
  jq -cn --arg a "$ALIAS" '[{name:$a, pane_id:"w1:p9", cwd:"x", agent_status:"idle"}]' > "$T/started.json"
  export CEL_PROC_DIR="$T/proc"; mkdir -p "$CEL_PROC_DIR/777"
  local e
  { printf '%s\0' HERDR_PANE_ID=w1:p9; for e in "$@"; do printf '%s\0' "${e//@T@/$T}"; done; } > "$CEL_PROC_DIR/777/environ"
  herdr() {
    printf '%s\n' "$*" >> "$HERDR_LOG"
    case "$1 $2" in
      "agent list") jq -c '{result:{agents:.}}' "$T/started.json" ;;
      "pane process-info") printf '{"result":{"process_info":{"pane_id":"w1:p9","shell_pid":4242,"foreground_process_group_id":777,"foreground_processes":[{"pid":777}]}}}' ;;
      "pane close") printf '[]' > "$T/started.json" ;;
      *) : ;;
    esac
  }
}

# THE REPO REVIEWER (docs/pipelines.md "The repo reviewer"): widget's
# pipeline, its recurring job `review` with role <role> (default reviewer).
_repo_reviewer_pipeline() { # <ws> [role]
  mkdir -p "$1/.cel/pipelines"
  cat >"$1/.cel/pipelines/widget.yaml" <<YAML
pipeline: widget
version: 1
limits: { budget_usd: 5, active_time: 2h }
steps:
  - id: land
    kind: script
    run: 'true'
recurring:
  - id: review
    trigger: pr_head
    role: ${2:-reviewer}
YAML
}
# Its job record says it is launching <key> (asked for by <author>).
_repo_reviewer_launching() { # <ws> <key> [author]
  local d="$1/.cel/recurring/widget/review"
  mkdir -p "$d"
  jq -cn --arg k "$2" --arg a "${3:-}" '{event:"queued", key:$k, what:"w", at:"2026-12-09T10:00:00Z"} + (if $a != "" then {author:$a} else {} end)' >>"$d/events.jsonl"
  jq -cn --arg k "$2" '{event:"launching", key:$k, seq:1, what:"w", at:"2026-12-09T10:00:01Z"}' >>"$d/events.jsonl"
}






# A SHARED AGENT'S JOB (docs/shared-agents.md "A job's session"): the box
# declares shared:reviewer and shared:qa (focus browser).
_shared_box() {
  mkdir -p "$XDG_DATA_HOME/cel/shared"
  cat >"$XDG_DATA_HOME/cel/shared/agents.yaml" <<'YAML'
version: 1
agents:
  - name: reviewer
    kind: reviewer
    about: Reviews a run's PR at its exact head, for any product.
  - name: qa
    kind: qa
    focus: browser
    about: Uses the change at its head in a browser.
YAML
}
# <product>'s record of shared:<agent> in workspace <ws> says it is
# launching job <seq>, <key>.
_shared_launching() { # <ws> <product> <key> <seq> [agent]
  local d="$1/.cel/shared/${5:-reviewer}/$2"
  mkdir -p "$d"
  jq -cn --arg k "$3" '{event:"queued", run:"r1", step:"review", round:1, key:$k, at:"2026-12-10T10:00:00Z"}' >>"$d/events.jsonl"
  jq -cn --arg k "$3" --argjson s "$4" '{event:"launching", key:$k, seq:$s, at:"2026-12-10T10:00:01Z"}' >>"$d/events.jsonl"
}
# A second workspace, beta, after _ws_pr_fixture's alpha: its one repo (and
# product) gadget, whose PR 12 is at $GADGET_HEAD; the stand-in forge answers
# for both.
_shared_gadget_ws() {
  T2="$(mktemp -d)"
  sed -e 's/^name: alpha/name: beta/' -e 's/widget/gadget/g' "$T/workspace.yaml" >"$T2/workspace.yaml"
  local g=(git -c user.email=t@t -c user.name=t) o="$T2/origin"
  mkdir -p "$o" && git -C "$o" init -q -b main
  "${g[@]}" -C "$o" commit -q --allow-empty -m 'gadget base'
  git -C "$o" checkout -q -b pr-head
  "${g[@]}" -C "$o" commit -q --allow-empty -m 'the gadget change under review'
  GADGET_HEAD="$(git -C "$o" rev-parse HEAD)"
  git -C "$o" update-ref refs/pull/12/head "$GADGET_HEAD"
  git -C "$o" checkout -q main
  git clone -q "$o" "$T2/repos/gadget"
  gh() {
    case "$*" in
      *"pr view"*gadget*|*gadget*"pr view"*) jq -n --arg h "$GADGET_HEAD" '{number:12, state:"OPEN", headRefOid:$h, baseRefName:"main"}' ;;
      *"pr view"*) jq -n --arg h "$HEAD_SHA" '{number:12, state:"OPEN", headRefOid:$h, baseRefName:"main"}' ;;
      *) return 1 ;;
    esac
  }
}
# Rex stands in: each launch appends its name, folder and inbox to
# $T/launches, its whole line (prefix and arguments) to $T/line-<name>, and
# what its runtime starts with ($T/probe, _probe_runtime) to $T/launch-env.
_shared_rex_capture() {
  _rex_preflight() { :; }
  _rex_launch() {
    printf '%s\t%s\t%s\n' "$1" "$3" "${_REX_INBOX:-}" >>"$T/launches"
    printf '%s\n' "$5 ${*:6}" >"$T/line-$1"
    bash -c "$5 $T/probe" && cat "$T/agent-env" >>"$T/launch-env" && printf '\n' >>"$T/launch-env"
    _REX_PANE=rex/s1/b1
  }
}
_shared_clean() { rm -rf "$T2"; _ws_gateway_clean; }




# --- Claude Code through the gateway ---------------------
# A `via: gateway` claude profile launches with Claude Code's gateway env: the
# base URL and the key as a launch-scoped substitution (never written), one
# generated --settings JSON that keeps the runtime's three hooks and carries
# the route's model env, and --model spelled the way the gateway serves it.
_claude_gw_ws() {
  _ws
  cat >>"$T/workspace.yaml" <<'YAML'
worker_profiles:
  gcl: { runtime: claude, model: claude-opus-5-5, via: gateway }
  gclspell: { runtime: claude, model: work/claude-opus-5-5, via: gateway }
  gcln: { runtime: claude, model: claude-opus-5-5 }
YAML
  _gw_state
  printf 'claude-test-api-key\n' >"$GWT/state/api-key"
  printf '{"type":"claude","account_uuid":"uuid-w","prefix":"omp"}' >"$GWT/state/auth/claude-11111111-w@example.com.json"
  printf '{"type":"claude","account_uuid":"uuid-p","prefix":"omp"}' >"$GWT/state/auth/claude-22222222-p@example.com.json"
  printf '  omp_include_all: true\n' >>"$CEL_CONFIG_FILE"
  cat >"$GWT/gwstub" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  ready) exit 0 ;;
  models)
    if [ -e "$CEL_GATEWAY_STATE/pools-applied.json" ]; then
      printf '%s\n' '{"data":[{"id":"work/claude-opus-5-5"},{"id":"personal/claude-opus-5-5"},{"id":"work/claude-haiku-5-5"},{"id":"work/claude-sonnet-5-5"},{"id":"work/claude-fable-5"}]}'
    else
      printf '%s\n' '{"data":[{"id":"claude-opus-5-5"},{"id":"omp/claude-opus-5-5"}]}'
    fi ;;
esac
EOS
  _pools_config
  CORE="$(mktemp -d)/core"
}
_claude_launch() { # <profile> [args] - one dry-run launch line, the workspace is $T
  ( cd "$T" && cmd_run orchestrator --repo widget --profile "$1" --dry-run "${@:2}" 2>&1 )
}








# --- the box's own claude login, once pools apply ---------------------------
# A claude launch with no `via: gateway` runs on the box's own Claude login, which
# no pool holds. Once the pools apply it is refused before anything moves - no role
# file, session claim, stop or pane - and the refusal names the agent, the profile,
# the workspace and its pool, with the fix as its last line (a restart that is
# refused keeps that line as its reason). A dry run refuses it the same way.
# A herdr that makes no pane and logs every call but the roster's: a refused
# launch must leave that log empty.
_box_login_herdr() {
  : >"$T/herdr.log"
  herdr() {
    case "$1 $2" in
      "agent list") printf '{"result":{"agents":[]}}' ;;
      *) printf 'herdr %s\n' "$*" >>"$T/herdr.log"; return 1 ;;
    esac
  }
}
# THE CHECK AND THE LAUNCH AGREE. Once pools apply, `cmd_gateway pools --json`
# lists a profile in its unbilled list exactly when a launch that binds it is
# refused on the box's own login. Each binding a launch takes its profile from
# (solo, orchestrator, lead, member, lane) has its own test over the rows that
# separate the cases: the profile's runtime claude, none (the runtime the launch
# defaults to, claude in this workspace) or omp, and via gateway or none. A row the
# check misses, or one it lists that the launch takes, is the bug.
#
# The workspace is built once per binding and each row rewrites only its profile
# lines from that base (a dry run writes nothing). A member's launch is real and
# writes its team state, so a member's rows rebuild the team.
_binding_table_setup() { # <binding> - the workspace, its registry, pools applied
  if [ "$1" = member ]; then _team_fixture builder
  else
    _ws_solo bundle
    herdr() { printf '{"result":{"workspace_id":"w9","pane_id":"w9:p1","agents":[]}}\n'; }
    [ "$1" != lead ] || sed -i 's/^    orchestrator: auto$/    orchestrator: auto\n    lead: true/' "$T/workspace.yaml"
  fi
  cp "$T/workspace.yaml" "$T/.table-base.yaml"
  export CEL_REGISTRY="$T/registry.yaml"; registry_add "$(ws_name "$T")" "$T" ""
  _pools_gateway; _pools_config; _pools_apply
}
_binding_table() { # <binding> - every row of one binding: the check and the launch agree
  local binding="$1" P=gtab runtime via body out rc listed refused tag fails=""
  [ "$binding" = member ] || _binding_table_setup "$binding"
  for runtime in claude empty omp; do
    for via in gateway none; do
      tag="$binding/$runtime/$via"
      [ "$binding" != member ] || _binding_table_setup member
      cp "$T/.table-base.yaml" "$T/workspace.yaml"
      body=""
      [ "$runtime" = empty ] || body="runtime: $runtime"
      if [ "$runtime" = omp ]; then body="${body:+$body, }model: celgw/claude-opus-5-5"; else body="${body:+$body, }model: claude-opus-5-5"; fi
      [ "$via" = none ] || body="${body:+$body, }via: gateway"
      printf 'worker_profiles:\n  %s: { %s }\n' "$P" "$body" >>"$T/workspace.yaml"
      case "$binding" in
        solo|orchestrator|lead) printf 'role_profiles:\n  %s: %s\n' "$binding" "$P" >>"$T/workspace.yaml" ;;
        member) printf 'role_profiles:\n  member: %s\n' "$P" >>"$T/workspace.yaml" ;;
        lane) mkdir -p "$T/.cel/solo/bundle/lane-ui"; printf '%s\n' "$P" >"$T/.cel/solo/bundle/lane-ui/launch-profile" ;;
      esac
      rc=0
      case "$binding" in
        member) out="$(_member_run)" || rc=$? ;;
        solo|lane) out="$(cd "$T" && cmd_run solo --product bundle --lane ui --dry-run 2>&1)" || rc=$? ;;
        orchestrator) out="$(cd "$T" && cmd_run orchestrator --product bundle --dry-run 2>&1)" || rc=$? ;;
        lead) out="$(cd "$T" && cmd_run lead --product bundle --dry-run 2>&1)" || rc=$? ;;
      esac
      listed=0
      jq -e --arg s ".profiles.$P" '[.unbilled[].field | endswith($s)] | any' <<<"$(cmd_gateway pools --json 2>/dev/null)" >/dev/null && listed=1
      refused=0; grep -q "would run claude on the box's own login" <<<"$out" && refused=1
      [ "$listed" = "$refused" ] || fails+="$tag: the check lists it $listed, the launch refuses it $refused"$'\n'
      if [ "$refused" = 1 ]; then
        [ "$rc" != 0 ] || fails+="$tag: refused but rc 0"$'\n'
      else
        # an omp launch can fail on its own catalog check (omp's models.yml), which
        # is not the refusal: only a claude launch must be admitted with rc 0
        [ "$rc" = 0 ] || [ "$runtime" = omp ] || fails+="$tag: admitted but rc $rc: $(tail -n 2 <<<"$out")"$'\n'
      fi
      [ "$binding" != member ] || _pools_clean
    done
  done
  [ "$binding" = member ] || _pools_clean
  [ -z "$fails" ] || { printf '%s' "$fails"; return 1; }
}


# --- pools by workspace: the map is strict ---------------------------------
# A workspace on the map bills its mapped pool, whoever launches for it; a
# launch that names another pool is refused by name. An unmapped workspace and
# core keep the order they always had (the spelled pool, the profile's, then
# the box default).
_pools_other_ws() { # <name> -> a dir holding a copy of the launch workspace, renamed
  local d; d="$(mktemp -d)/$1"; mkdir -p "$d/repos/widget"
  sed "s/^name: alpha\$/name: $1/" "$T/workspace.yaml" >"$d/workspace.yaml"
  printf '%s' "$d"
}
_pools_launch_in() { # <dir> <profile|reviewer> [args] - one dry-run launch line from <dir>
  local dir="$1" what="$2"; shift 2
  if [ "$what" = reviewer ]; then
    ( cd "$dir" && cmd_run reviewer --repo widget --pr 12 --dry-run "$@" 2>&1 )
  else
    ( cd "$dir" && cmd_run orchestrator --repo widget --profile "$what" --dry-run "$@" 2>&1 )
  fi
}












# --- a launch's skills view is its product's, whichever kind of launch -------------
# The products workspace (bundle: widget and gadget; lone, an implicit product of its
# own), a skill of bundle's, one of lone's and one of the workspace's, with every view
# linked as ws sync links them. A launch's dry run names the view it gets.
_skv_skill() { # <folder> <name>
  mkdir -p "$1"
  printf -- '---\nname: %s\ndescription: %s skill.\n---\nbody\n' "$2" "$2" > "$1/SKILL.md"
}

# An undeclared repo, added to the products workspace's repos, with its checkout.
_skv_repo() { # <name>
  sed -i "s/^repos:\$/repos:\n  - name: $1\n    url: git@github.com:someone\/$1.git\n    prefix: UN\n    gate: bun test/" "$T/workspace.yaml"
  mkdir -p "$T/repos/$1"
}
_skv_products() { # the products workspace in $T, its skills and their views
  cp "$CEL_ROOT/tests/fixtures/ws-products/workspace.yaml" "$T/"
  mkdir -p "$T/repos/widget" "$T/repos/gadget" "$T/repos/lone"
  printf 'review:\n  runtime: claude\n  model: claude-opus-5-5\n' >> "$T/workspace.yaml"
  _skv_skill "$T/.cel/products/bundle/skills/bundle-only" bundle-only
  _skv_skill "$T/.cel/products/lone/skills/lone-only" lone-only
  _skv_skill "$T/skills/ws-shared" ws-shared
  ws_link_vendored_skills "$T" >/dev/null 2>&1
  # A product's launch asks Rex where its window goes: a Rex with no session, as a box
  # with no product session has. Without it the launch reaches the suite's fence.
  mkdir -p "$T/bin"
  printf '#!/bin/sh\ncase "$*" in *"ls --json"*) echo %s ;; *) exit 1 ;; esac\n' "'{\"sessions\":[]}'" > "$T/bin/rex"
  chmod +x "$T/bin/rex"; export CEL_REX_BIN="$T/bin/rex"
}
_skv_fixture() { _reviewer_gateway_fixture; _skv_products; }
_skv_solo() { # bundle in solo mode: its solo agent, its lanes, and its direct panes
  source "$CEL_ROOT/lib/mode.sh"
  ( cd "$T" && cmd_mode bundle solo --no-restart ) >/dev/null 2>&1
}
_skv_lead() { # bundle has a lead
  sed -i 's/^    orchestrator: auto$/    orchestrator: auto\n    lead: true/' "$T/workspace.yaml"
  printf 'runtime: { orchestrator: omp }\n' >> "$T/workspace.yaml"
}
# The records the repo reviewer's job and the shared agents' jobs launch: widget's PR 12
# at one head, for bundle.
_skv_records() {
  local k="widget#12@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" d="$T/.cel/recurring/bundle/review"
  _shared_box
  _shared_launching "$T" bundle "$k" 3 reviewer
  _shared_launching "$T" bundle "$k" 4 qa
  mkdir -p "$d"
  jq -cn --arg k "$k" '{event:"queued", key:$k, what:"w", at:"2026-12-09T10:00:00Z"}' >> "$d/events.jsonl"
  jq -cn --arg k "$k" '{event:"launching", key:$k, seq:1, what:"w", at:"2026-12-09T10:00:01Z"}' >> "$d/events.jsonl"
}
# A team member of bundle: a reader on widget, its row, scope packet and launch token,
# made by the team fixture and moved to bundle.
_skv_member() {
  _team_fixture qa
  _gw_state
  _reviewer_gateway_stub
  _skv_products
  jq '.product = "bundle"' "$TD/team.json" > "$TD/team.json.tmp" && mv "$TD/team.json.tmp" "$TD/team.json"
}
# One kind of launch's dry run, as the launch line it names.
_skv_kind() { # <kind>
  case "$1" in
    direct-repo)        cmd_run --repo widget --dry-run ;;
    direct-gadget)      cmd_run --repo gadget --dry-run ;;
    direct-lone)        cmd_run --repo lone --dry-run ;;
    orchestrator)       cmd_run orchestrator --product bundle --dry-run ;;
    lead)               cmd_run lead --product bundle --dry-run ;;
    lane)               cmd_run solo --product bundle --lane web --dry-run ;;
    reviewer)           cmd_run reviewer --repo widget --pr 12 --dry-run ;;
    reviewer-qa)        cmd_run reviewer --repo widget --pr 12 --qa browser --dry-run ;;
    reviewer-focus)     cmd_run reviewer --repo widget --pr 12 --focus security --dry-run ;;
    reviewer-job)       cmd_run reviewer --repo widget --pr 12 --job review --dry-run ;;
    reviewer-shared)    cmd_run reviewer --repo widget --pr 12 --shared reviewer --session-backend rex --dry-run ;;
    reviewer-shared-qa) cmd_run reviewer --repo widget --pr 12 --shared qa --qa browser --session-backend rex --dry-run ;;
    member)             cmd_run member --team login --member "$ALIAS" --dry-run ;;
    direct-mismatch)        cmd_run --product bundle --repo lone --dry-run ;;
    orchestrator-mismatch)  cmd_run orchestrator --product bundle --repo lone --dry-run ;;
    lead-mismatch)          cmd_run lead --product bundle --repo lone --dry-run ;;
    direct-matching)        cmd_run --product bundle --repo gadget --dry-run ;;
    orchestrator-matching)  cmd_run orchestrator --product bundle --repo gadget --dry-run ;;
    direct-same-name)       cmd_run --repo bundle --dry-run ;;
    reviewer-same-name)     cmd_run reviewer --repo bundle --pr 12 --dry-run ;;
    orchestrator-same-name) cmd_run orchestrator --repo bundle --dry-run ;;
    direct-alpha)           cmd_run --repo alpha --dry-run ;;
  esac
}
_skv_run() { ( cd "$T" && _skv_kind "$1" ) 2>&1; } # <kind> -> its dry run; its status is the launch's
# The launch names <view> as its one skills view: no other view the workspace has (its
# products', the workspace's) appears in its dry run.
_skv_only() { # <dry run> <view> -> 0 when <view> is the only skills view it names
  local v
  for v in "$T/.cel/products/bundle/launch-skills" "$T/.cel/products/lone/launch-skills" "$T/.cel/skills"; do
    if [ "$v" = "$2" ]; then
      [[ "$1" == *"$v"* ]] || { echo "names no skills view $v"; return 1; }
    elif [[ "$1" == *"$v"* ]]; then
      echo "names $v, not $2"; return 1
    fi
  done
  return 0
}


# --- subagent task classes (cel subagents, b92) ------------------------------
# The box config's `subagents:` section names a model per task class, as a box
# default and per-workspace overrides (<workspace>.<class>). Every omp launch
# writes them into its modelRoles overlay, and every Claude Code launch into its
# subagent env, in the launch's pool; Pi subagents use their parent's model.
_classes_registry() { printf 'workspaces:\n  alpha: {path: "%s"}\n' "$T" >"$GWT/registry.yaml"; export CEL_REGISTRY="$GWT/registry.yaml"; }
_classes_config() { # appended after the gateway section
  cat >>"$CEL_CONFIG_FILE" <<'YAML'
subagents:
  scout: claude-haiku-5-5
  plan: claude-fable-5:auto
  alpha.routine: claude-sonnet-5-5
YAML
}











# A yq shim on PATH logs every call. The box config's subagents section is read through yq, so the count of those
# reads is what a list or a launch costs: one read, however many workspaces there are.
_subagent_yq_shim() {
  local real; real="$(command -v yq)"
  mkdir -p "$GWT/yqbin"
  cat >"$GWT/yqbin/yq" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$GWT/yq.log"
exec "$real" "\$@"
SH
  chmod +x "$GWT/yqbin/yq"
  : >"$GWT/yq.log"
  export PATH="$GWT/yqbin:$PATH"
}
_subagent_yq_off() { export PATH="${PATH#"$GWT/yqbin:"}"; }
_subagent_section_reads() { grep -c subagents "$GWT/yq.log" || true; }
