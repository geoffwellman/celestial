# shellcheck shell=bash
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
# `cel gateway` - several subscriptions behind one loopback door, served by
# CLIProxyAPI.
#
# Nothing here starts a proxy, contacts an account or touches the owner's
# ~/.pi/agent/models.json: `cli-proxy-api`, `herdr`, `omp` and `curl` are stubs
# on a prepended PATH that log their argv and print canned JSON, the config
# file and the auth-dir are fixtures under mktemp, and the fixture token is
# asserted AGAINST - one api-key unlocks every subscription in the vault, so it
# must never reach stdout, a service file or models.json.
#
# THE OMP STUB IS A TRIPWIRE. No `cel gateway` verb may shell out to omp; if
# one does, the argv log it writes fails test_no_gateway_verb_invokes_omp
# (tests/gateway.test.sh) rather than being discovered on a live box.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/gateway.sh"

GW_FIXTURE_SECRET='gw-fixture-secret-do-not-print'

# The auth-dir as CLIProxyAPI really writes it (SPIKE-cliproxy.report.md):
# one OAuth JSON per account, `claude-<hash>-<email>.json` and
# `codex-<hash>-<email>-<plan>.json`. The plan rides in the codex filename and
# nowhere else, which is why status reads the NAME and not only the contents.
_gw_auth_fixture() { # <dir>
  local d="$1"
  mkdir -p "$d"; chmod 700 "$d"
  cat >"$d/claude-a1b2c3d4-someone@example.invalid.json" <<EOF
{"access_token":"$GW_FIXTURE_SECRET","refresh_token":"$GW_FIXTURE_SECRET",
 "account":{"email_address":"someone@example.invalid","uuid":"aaaaaaaa-1111"}}
EOF
  cat >"$d/codex-9f8e7d6c-other@example.invalid-plus.json" <<EOF
{"access_token":"$GW_FIXTURE_SECRET",
 "account":{"email_address":"other@example.invalid"}}
EOF
  chmod 600 "$d"/*.json
}

_gw_setup() {
  T="$(mktemp -d)"
  mkdir -p "$T/bin" "$T/pi"
  export CEL_CONFIG_FILE="$T/config.yaml"
  export CEL_GATEWAY_STATE="$T/state"
  # The box's agents and sandboxes are read from their receipts under XDG_DATA_HOME and CEL_REX_STATE (an apply names what
  # they would break): fixtures, never the owner's live receipts. The owner's values come back at teardown.
  _GW_XDG_SAVED="${XDG_DATA_HOME-__unset__}"
  export XDG_DATA_HOME="$T/xdg" CEL_REX_STATE="$T/rex"
  # The registry is a FIXTURE too: pools --check and --json read the box's workspaces from it, never the live one.
  export CEL_REGISTRY="$T/registry.yaml"
  # services.d is a FIXTURE, always: `cel gateway install` registers a box
  # service, and a test that let it write to the real ~/.config/cel/services.d
  # left the live steward sweeping services this suite invented.
  export CEL_SERVICES_D="$T/services.d"
  export CEL_SERVICES_STATE="$T/services-state"
  export CEL_PI_AGENT_DIR="$T/pi"
  export CEL_PI_CODEX_CATALOG_FILE="$T/pi-catalog.json"
  jq -n '
    {off:null,minimal:null,low:"low",medium:"medium",high:"high",xhigh:"xhigh",max:"max"} as $map |
    {supportsMidConvoEffort:true,supportsMidConvoSystemMessages:true,supportsMidConvoToolChanges:true,
     forceAdaptiveThinking:true,supportsTemperature:false,supportsStrictTools:true} as $compat |
    [{id:"gpt-5.5",name:"GPT fixture",api:"openai-responses",contextWindow:272000,maxTokens:128000,reasoning:true,input:["text","image"],thinkingLevelMap:{medium:"medium"}},
     (["claude-sonnet-4-6","claude-opus-5-5","claude-sonnet-5-5"][] |
       {id:.,name:.,api:"anthropic-messages",contextWindow:1000000,maxTokens:128000,reasoning:true,input:["text","image"],thinkingLevelMap:$map,compat:$compat})]
  ' >"$CEL_PI_CODEX_CATALOG_FILE"
  unset CEL_GATEWAY_STUB
  cat >"$T/bin/claude" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' 'Claude Code 2.1.299'
EOF
  chmod +x "$T/bin/claude"
  cat >"$T/bin/cli-proxy-api" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/cpa.argv"
exit 0
EOF
  # THE TRIPWIRE. Any omp invocation from a gateway verb lands here.
  cat >"$T/bin/omp" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/omp.argv"
exit 0
EOF
  # `herdr agent list` is the box's Herdr roster: an empty one, as a box with no Herdr panes answers, so cel agent list reads
  # (its Rex receipts are the fixtures' own, under CEL_REX_STATE)
  cat >"$T/bin/herdr" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/herdr.argv"
printf '%s\n' '{"result":{"agents":[]}}'
exit 0
EOF
  # The only HTTP this feature does: an unauthenticated GET /healthz and a
  # bearer-authenticated GET /v1/models. The stub records the whole argv so a
  # test can prove what was and was not sent.
  cat >"$T/bin/curl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/curl.argv"
url=""
for a in "\$@"; do case "\$a" in http://*|https://*) url="\$a" ;; esac; done
case "\$url" in
  *:8319/healthz) exit "\${GW_DOOR_DOWN:-0}" ;;
  */healthz)   exit "\${GW_DOWN:-0}" ;;
  */v1/models)
    [ -z "\${GW_MODELS_DOWN:-}" ] || exit 22
    if [ -n "\${GW_MODELS:-}" ]; then printf '%s\n' "\$GW_MODELS"; else
    # THE SERVED NAMES, as the running gateway lists them (measured, claude-facts/q12): with its switch on, a plain claude id is NOT
    # listed and each account's <prefix>/<id> is; with it off, the plain ids are listed and the prefixed ones as well. GW_PLAIN_ALWAYS
    # lists the plain ids whatever the switch says (a gateway that takes the PUT and still serves plain names).
    [ -f "$T/live-force" ] || yq -r '.["force-model-prefix"]' "$T/state/config.yaml" >"$T/live-force"
    # GW_STALE_NAMES (words): prefixes the gateway goes on serving whatever the accounts now carry (a pool name left behind)
    pre="\$( { for f in "$T/state/auth"/claude-*.json; do [ -f "\$f" ] && jq -r '.prefix // empty' "\$f"; done; printf '%s\n' \${GW_STALE_NAMES:-}; } | sort -u | jq -Rsc 'split("\n") | map(select(length > 0))')"
    printf '%s' '{"data":[{"id":"gpt-5.5","context_length":272000,"max_output_tokens":8192},{"id":"claude-sonnet-4-6","context_length":200000,"max_output_tokens":64000},{"id":"claude-opus-5-5","context_length":1000000,"max_output_tokens":128000},{"id":"claude-opus-4-8","context_length":1000000,"max_output_tokens":128000},{"id":"claude-custom-unknown","context_length":200000,"max_output_tokens":64000}]}' \
      | jq -c --arg live "\$(cat "$T/live-force")" --arg plain "\${GW_PLAIN_ALWAYS:-}" --argjson pre "\$pre" '
          {data: ((if (\$live == "true") and (\$plain == "") then [.data[] | select((.id | contains("/")) or ((.id | startswith("claude-")) | not))] else .data end)
            + [\$pre[] as \$p | ({id: (\$p + "/claude-opus-5-5")}, {id: (\$p + "/claude-sonnet-4-6")})])}'
    fi ;;
  */v0/management/force-model-prefix)
    # THE SWITCH, as the running gateway has it (measured on cli-proxy-api 8.0.29, claude-facts/q12: PUT {"value": bool} takes
    # effect live in both directions; the gateway does NOT read a config file moved over its own, so its value is its own
    # state, taken from the config only when it starts: $T/live-force). GW_SWITCH_FAIL refuses the PUT; GW_IGNORE_PUT answers
    # it and leaves the value as it was.
    m=GET; body=""; prev=""
    for a in "\$@"; do case "\$prev" in -d) body="\$a" ;; esac; [ "\$a" = PUT ] && m=PUT; prev="\$a"; done
    [ -f "$T/live-force" ] || yq -r '.["force-model-prefix"]' "$T/state/config.yaml" >"$T/live-force"
    if [ "\$m" = PUT ]; then
      [ -z "\${GW_SWITCH_FAIL:-}" ] || exit 22
      [ -n "\${GW_IGNORE_PUT:-}" ] || printf '%s' "\$body" | jq -r '.value' >"$T/live-force"
      printf '{"status":"ok"}'; exit 0
    fi
    printf '{"force-model-prefix":%s}\n' "\$(cat "$T/live-force")" ;;
  */v0/management/auth-files/status)
    : > "$T/patched"
    # CLIProxyAPI's on/off: the PATCH names the file and its disabled flag, and the stub rewrites that file's flag the way the gateway does. GW_STATUS_FAIL makes the gateway refuse the PATCH and leaves the file as it was.
    prev=""; for a in "\$@"; do
      if [ "\$prev" = -d ]; then
        printf '%s\n' "\$a" >> "$T/curl.status.body"
        f="$T/state/auth/\$(printf '%s' "\$a" | jq -r .name)"
        [ -z "\${GW_STATUS_FAIL:-}" ] && [ -f "\$f" ] && jq --argjson d "\$(printf '%s' "\$a" | jq '.disabled')" '.disabled = \$d' "\$f" >"\$f.tmp" && mv "\$f.tmp" "\$f"
      fi
      prev="\$a"; done
    printf '%s\n' "\${http_proxy:-}\${HTTP_PROXY:-}\${https_proxy:-}\${HTTPS_PROXY:-}\${all_proxy:-}\${ALL_PROXY:-}" >> "$T/curl.proxyenv"
    cat >/dev/null
    [ -z "\${GW_STATUS_FAIL:-}" ] || exit 22
    # GW_STATUS_TIMEOUT: the change took effect (above) but the client was cut off before the answer
    [ -z "\${GW_STATUS_TIMEOUT:-}" ] || exit 28
    printf '{"status":"ok"}' ;;
  */v0/management/auth-files)
    # the gateway's own listing, each file's disabled flag as it stands; GW_LIST_DOWN makes it unreadable
    cat >/dev/null
    [ -z "\${GW_LIST_DOWN:-}" ] || exit 22
    # GW_LIST_FAIL_AFTER_PATCH: the listing is unreadable once a PATCH has been sent
    [ -z "\${GW_LIST_FAIL_AFTER_PATCH:-}" ] || [ ! -e "$T/patched" ] || exit 22
    for f in "$T/state/auth"/*.json; do [ -f "\$f" ] || continue; jq -c --arg n "\$(basename "\$f")" '{name: \$n, disabled: (.disabled == true), status: "active"}' "\$f"; done | jq -sc '{files: .}' ;;
  */v0/management/auth-files/fields)
    prev=""; for a in "\$@"; do
      if [ "\$prev" = -d ]; then
        printf '%s\n' "\$a" >> "$T/curl.body"
        # CLIProxyAPI rewrites the auth file a PATCH names; the stub does the same, so a later apply sees the prefix the gateway left.
        f="$T/state/auth/\$(printf '%s' "\$a" | jq -r .name)"
        [ -f "\$f" ] && jq --arg p "\$(printf '%s' "\$a" | jq -r .prefix)" '.prefix = \$p' "\$f" >"\$f.tmp" && mv "\$f.tmp" "\$f"
      fi
      prev="\$a"; done
    printf '%s\n' "\${http_proxy:-}\${HTTP_PROXY:-}\${https_proxy:-}\${HTTPS_PROXY:-}\${all_proxy:-}\${ALL_PROXY:-}" >> "$T/curl.proxyenv"
    cat >/dev/null
    printf '{"status":"ok"}' ;;
  *) exit 7 ;;
esac
EOF
  chmod +x "$T/bin/cli-proxy-api" "$T/bin/omp" "$T/bin/herdr" "$T/bin/curl"
  # THE CALLER LOOK'S SEAMS (lib/gateway-callers.sh), fixtures always. The gateway's journal is journal.log (journal.fail makes
  # it unreadable); the TCP table is ss.out (ss.fail makes it unreadable); the process table is CEL_PROC_DIR, empty unless a
  # test fills it; the user manager says the gateway is a unit unless unit.inactive is there. Each stub logs its argv, so a
  # test can say what the look ran and what it did not.
  printf '[2026-11-20 08:00:01] [--------] [info ] [events.go:141] started\n' >"$T/journal.log"
  export CEL_PROC_DIR="$T/proc" CEL_SYSTEMD_DIR="$T/units"
  mkdir -p "$CEL_PROC_DIR" "$CEL_SYSTEMD_DIR"
  cat >"$T/bin/journalctl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/journalctl.argv"
[ ! -e "$T/journal.fail" ] || exit 1
[ ! -f "$T/journal.log" ] || cat "$T/journal.log"
exit 0
EOF
  cat >"$T/bin/ss" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/ss.argv"
[ ! -e "$T/ss.fail" ] || exit 1
[ ! -f "$T/ss.out" ] || cat "$T/ss.out"
exit 0
EOF
  cat >"$T/bin/systemctl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/systemctl.argv"
case "\$*" in *is-active*cel-auth-gateway.service) [ ! -e "$T/unit.inactive" ]; exit \$? ;; esac
exit 0
EOF
  chmod +x "$T/bin/journalctl" "$T/bin/ss" "$T/bin/systemctl"
  PATH="$T/bin:$PATH"
}
_gw_teardown() {
  rm -rf "$T"
  unset CEL_CONFIG_FILE CEL_GATEWAY_STATE CEL_PI_AGENT_DIR CEL_SERVICES_D CEL_SERVICES_STATE CEL_PI_CODEX_CATALOG_FILE CEL_REX_STATE CEL_PROC_DIR CEL_SYSTEMD_DIR
  if [ "${_GW_XDG_SAVED-__unset__}" = __unset__ ]; then unset XDG_DATA_HOME; else export XDG_DATA_HOME="$_GW_XDG_SAVED"; fi
}

# CLIProxyAPI names a claude file after its ORGANISATION (the hash in the
# name), so two seats of one organisation share it. Each account's own id is
# 6 hex of sha256 of the file's account_uuid (codex: account_id).
_gw_acct_id() { printf '%s' "$1" | sha256sum | cut -c1-6; }
_gw_seats_fixture() { # <dir>
  local d="$1"
  mkdir -p "$d"; chmod 700 "$d"
  printf '{"type":"claude","access_token":"%s","account_uuid":"uuid-seat-one","organization_uuid":"org-shared"}\n' \
    "$GW_FIXTURE_SECRET" >"$d/claude-c0ffee11-seat-one@example.com.json"
  printf '{"type":"claude","access_token":"%s","account_uuid":"uuid-seat-two","organization_uuid":"org-shared","disabled":true}\n' \
    "$GW_FIXTURE_SECRET" >"$d/claude-c0ffee11-seat-two@example.com.json"
  printf '{"type":"claude","access_token":"%s","account_uuid":"uuid-solo","organization_uuid":"org-solo"}\n' \
    "$GW_FIXTURE_SECRET" >"$d/claude-d00d0001-solo@example.com.json"
  printf '{"type":"codex","access_token":"%s","account_id":"acct-codex"}\n' \
    "$GW_FIXTURE_SECRET" >"$d/codex-9f8e7d6c-coder@example.com-plus.json"
  chmod 600 "$d"/*.json
  SEAT1="$(_gw_acct_id uuid-seat-one)"; SEAT2="$(_gw_acct_id uuid-seat-two)"; SOLO="$(_gw_acct_id uuid-solo)"
}
_gw_pools_config() { # <yaml under gateway:> - keeps the installed port
  local port; port="$(gateway_port)"
  printf 'gateway:\n  port: %s\n%s\n' "$port" "$1" >"$CEL_CONFIG_FILE"
}
_gw_pools_check() { # -> output in POOLS_OUT, rc in POOLS_RC
  POOLS_RC=0; POOLS_OUT="$(cmd_gateway pools --check 2>&1)" || POOLS_RC=$?
}

_gw_two_pools() { # the seats fixture split into work (both seats) and personal
  _gw_pools_config "  pools:
    work: { accounts: [\"$SEAT1\", \"$SEAT2\"] }
    personal: { accounts: [\"$SOLO\"] }
  default_pool: work
  default_overflow: personal"
}

#
# THE REAL SHAPES, cut down from a box (tests/fixtures/gateway-capabilities): the
# gateway's /v1/models (ids only - it states no capabilities), OMP's newest
# authoritative cache rows (Codex keyed `openai-codex:models-v2:<ver>`, with
# `audio` input and a `persistent` effort) and Pi's own native catalog rows.
# The Pi helper and omp's writer read them for real; the cache is a real
# sqlite file, and the Pi seam holds what the real helper printed for it.
# Cut down to a few ids per kind (an adaptive and a budget Claude, astra, an id
# the cache has but the gateway no longer publishes, an image model); fields no
# reader uses are dropped and each name is its id.
GW_CAPS="$CEL_ROOT/tests/fixtures/gateway-capabilities"
# The published ids no source on that box describes, as the owner lists them.
GW_CAPS_LISTED='claude-3-5-haiku-20241022, codex-auto-review, gpt-5.6-sol, gpt-6-chat-thinking'
_gw_caps_setup() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  export CEL_OMP_AGENT_DIR="$T/omp"; mkdir -p "$T/omp"
  python3 -c 'import json, sqlite3, sys
rows = json.load(open(sys.argv[2]))
with sqlite3.connect(sys.argv[1]) as db:
 db.execute("CREATE TABLE model_cache (provider_id TEXT, version INTEGER, updated_at INTEGER, authoritative INTEGER, models TEXT)")
 db.executemany("INSERT INTO model_cache VALUES (?, ?, ?, ?, ?)", [(r["provider"], r["version"], r["updated"], r["authoritative"], json.dumps(r["models"])) for r in rows])' \
    "$T/omp/models.db" "$GW_CAPS/model-cache-rows.json" || return 1
  local pkg="$T/pi-pkg/node_modules/@earendil-works/pi-coding-agent" ai
  ai="$pkg/node_modules/@earendil-works/pi-ai"
  mkdir -p "$pkg/dist/bundle" "$ai/dist/providers/data"
  printf '{"name":"@earendil-works/pi-coding-agent","type":"module"}' >"$pkg/package.json"
  printf '{"name":"@earendil-works/pi-ai","type":"module","exports":{".":{"import":"./dist/index.js"}}}' >"$ai/package.json"
  : >"$pkg/dist/bundle/cli.js"; : >"$ai/dist/index.js"
  cp "$GW_CAPS"/pi-native/*.json "$ai/dist/providers/data/"
  node "$CEL_ROOT/tools/pi/codex-catalog.mjs" "$pkg/dist/bundle/cli.js" "$T/omp/models.db" >"$CEL_PI_CODEX_CATALOG_FILE" 2>"$T/helper.err" \
    || { echo "the Pi helper refused the real cache: $(cat "$T/helper.err")"; return 1; }
  export GW_MODELS; GW_MODELS="$(jq -c . "$GW_CAPS/v1-models.json")"
}
_gw_caps_teardown() { unset GW_MODELS CEL_OMP_AGENT_DIR; _gw_teardown; }

# The published ids a runtime must carry with data: Codex chat ids and Claude
# ids (omp: its omp/<claude id> spellings), not image models, not listed.
_gw_caps_wanted() { # <pi|omp>
  jq -c --arg rt "$1" --argjson l "$(gateway_models_without_caps_json)" --arg re "$GATEWAY_CODEX_ID_RE" --arg img "$GATEWAY_IMAGE_ID_RE" '
    [.data[].id | select(if $rt == "omp" and startswith("omp/") then (sub("^omp/"; "") | startswith("claude-") and (IN($l[]) | not))
      else (contains("/") | not) and (if $rt == "pi" then startswith("claude-") else false end or (test($re) and (test($img) | not))) and (IN($l[]) | not) end)]
    | unique' "$GW_CAPS/v1-models.json"
}

# A vault with a PERSONAL claude account the omp orchestrator must never use,
# two pool accounts, and a personal codex account. The email is matched in the
# filename AND in the JSON, case-insensitively, so a file whose name lost the
# address still cannot slip into the omp pool.
_gw_omp_vault() { # <dir>
  local d="$1"
  mkdir -p "$d"; chmod 700 "$d"
  printf '{"type":"claude","email":"Me@Personal.invalid","access_token":"%s"}' "$GW_FIXTURE_SECRET" \
    >"$d/claude-11111111-me@personal.invalid.json"
  printf '{"type":"claude","email":"pool-a@example.invalid","access_token":"%s"}' "$GW_FIXTURE_SECRET" \
    >"$d/claude-22222222-pool-a@example.invalid.json"
  printf '{"type":"claude","account":{"email_address":"me@personal.invalid"},"access_token":"%s"}' "$GW_FIXTURE_SECRET" \
    >"$d/claude-33333333-renamed.json"
  printf '{"type":"claude","email":"pool-b@example.invalid","prefix":"omp","access_token":"%s"}' "$GW_FIXTURE_SECRET" \
    >"$d/claude-44444444-pool-b@example.invalid.json"
  printf '{"type":"codex","email":"me@personal.invalid","access_token":"%s"}' "$GW_FIXTURE_SECRET" \
    >"$d/codex-55555555-me@personal.invalid-plus.json"
  chmod 600 "$d"/*.json
}

# The catalog omp itself resolved for its built-in anthropic provider: the
# thinking MODE lives only here (`omp models --json` flattens it to levels),
# and a guessed mode is how pi earned its thinking.type.disabled 400s.
_gw_omp_catalog() { # <file>
  cat >"$1" <<'EOF'
[{"id":"claude-sonnet-4-6","name":"Claude Sonnet 4.6","reasoning":true,"input":["text","image"],
  "contextWindow":1000000,"maxTokens":128000,
  "thinking":{"mode":"anthropic-adaptive","efforts":["low","medium","high"],"prefixBinding":true},
  "compat":{"officialEndpoint":true},"baseUrl":"https://api.anthropic.com/v1"}]
EOF
}

#
# A workspace on this box for the pools checks: the alpha fixture renamed and
# given a kind, registered in this test's own registry.
_gw_ws() { # <name> <kind> [workspace.yaml lines to append] -> its dir
  local d="$T/ws-$1"
  mkdir -p "$d"
  cp "$CEL_ROOT/tests/fixtures/ws-alpha/workspace.yaml" "$d/workspace.yaml"
  sed -i "s/^name: alpha\$/name: $1/; s/^kind: hustle\$/kind: $2/" "$d/workspace.yaml"
  [ -z "${3:-}" ] || printf '%s\n' "$3" >>"$d/workspace.yaml"
  declare -F registry_add >/dev/null || . "$CEL_ROOT/lib/registry.sh"
  registry_add "$1" "$d" ""
  printf '%s' "$d"
}

#
# With gateway.pools set, each workspace on the box gets a pool (its map, else
# gateway.default_pool), and so does core (core.pool, else the default). One that
# would get none is a fault: apply, its dry run and --apply --json refuse and
# change nothing, and --check and --json name each with the two ways out. A save
# may leave one until the pools are applied, so the owner can map it; once they
# are applied a save re-applies, and refuses the same.
_gw_no_pool_fixture() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_door_bin_stub
  _gw_ws alpha hustle >/dev/null
  _gw_ws beta personal >/dev/null
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  workspace_pools:
    alpha: work"
}

# Once pools apply, clients reach the gateway through the door (cel gateway-door)
# with their workspace's door token. Before they apply, none of this exists.
_gw_door_config() { # the seats fixture's two pools, and the workspace map
  _gw_two_pools
  printf '  workspace_pools:\n    acme: work\n    blue: personal\n' >>"$CEL_CONFIG_FILE"
}
_gw_door_bin_stub() { # a runtime that has the door: its probe answers the usage line
  cat >"$T/bin/cel-door" <<'EOS'
#!/usr/bin/env bash
[ "${1:-}" = gateway-door ] && [ "${2:-}" = --probe ] && { echo "usage: cel gateway-door" >&2; exit 2; }
exit 9
EOS
  chmod +x "$T/bin/cel-door"
  CEL_TEST_DOOR_BIN="$T/bin/cel-door"
  export CEL_TEST_DOOR_BIN
}

# The reading file of the vault sign-in with this email. A reading is kept under the sign-in's own file
# (b256), so a seeded reading must name that file, never the email alone.
_gw_seat_reading() { # <seat email> -> the cache file its reading is kept in
  . "$CEL_ROOT/lib/quota.sh"
  local p a l f
  while IFS=$'\t' read -r p a l f; do
    [ "$l" = "$1" ] && { _sub_cache_file "$p" "$a" "${f##*/}"; return 0; }
  done < <(_cpa_accounts)
  return 1
}

# Home shows an account whose provider rejected its token as needing a login again; its pool must not
# count it. The last quota reading says so (needs_login); nothing here reads a provider.
_gw_login_dead() { # <seat email> - the cached quota reading that says its login is dead, taken three hours ago
  . "$CEL_ROOT/lib/quota.sh"
  local f; f="$(_gw_seat_reading "$1")" || return 1; mkdir -p "${f%/*}"
  jq -nc --arg a "$1" '{provider: "claude", account: $a, label: $a, source: "cliproxy", windows: [], extra: {state: "needs_login", reason: "needs login: cel gateway login claude"}}' >"$f"
  touch -d '3 hours ago' "$f"
}

_gw_email_seat_one() { # the seat-one credential names its email, as a logged-in one does: the pools read the vault by it
  local f; f="$(gateway_auth_dir)/claude-c0ffee11-seat-one@example.com.json"
  jq '. + {email: "seat-one@example.com"}' "$f" >"$f.new" && mv "$f.new" "$f" && chmod 600 "$f"
}
_gw_spent_reading() { # <seat email> - a live reading: the five-hour window at 100%, resetting in two hours
  . "$CEL_ROOT/lib/quota.sh"
  local f r; f="$(_gw_seat_reading "$1")" || return 1; mkdir -p "${f%/*}"
  r="$(date -u -d '+2 hours' +%Y-%m-%dT%H:%M:%SZ)"
  jq -nc --arg a "$1" --arg r "$r" '{provider: "claude", account: $a, label: $a, source: "cliproxy",
    windows: [{name: "5h", scope: null, used_pct: 100, resets_at: $r}], extra: {state: "enabled", reason: ""}}' >"$f"
}

_gw_account_setup() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_two_pools
}

# One row of tests/fixtures/account-questions.json, run through the real verb: its question is the row's, in its words.
_gw_question_case() { # <row json> -> 0 when the verb asks the row's question
  local c="$1" provider pooled applied on id verb js f
  provider="$(jq -r .provider <<<"$c")"; pooled="$(jq -r .pooled <<<"$c")"
  applied="$(jq -r .applied <<<"$c")"; on="$(jq -r .on <<<"$c")"
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_ws alpha hustle >/dev/null
  if [ "$provider" = claude ] && [ "$pooled" = false ]; then
    _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
  workspace_pools:
    alpha: work"
    id="$SOLO"
    f="$(gateway_auth_dir)/claude-d00d0001-solo@example.com.json"
  elif [ "$provider" = codex ]; then
    _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  default_pool: personal
  workspace_pools:
    alpha: work"
    id="$(_gw_acct_id acct-codex)"
    f="$(gateway_auth_dir)/codex-9f8e7d6c-coder@example.com-plus.json"
  else
    _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  default_pool: personal
  workspace_pools:
    alpha: work"
    id="$SEAT1"; [ "$on" = false ] || id="$SEAT2"
    f=""
  fi
  # turning on needs the account off: the fixtures are on, so the row's own starting state is made here
  if [ "$on" = true ] && [ -n "$f" ]; then
    jq '.disabled = true' "$f" >"$f.tmp" && mv "$f.tmp" "$f"
  fi
  [ "$applied" != true ] || : >"$(gateway_pools_applied_file)"
  verb=off; [ "$on" = true ] && verb=on
  js="$(cmd_gateway account "$verb" "$id" --json)" || true
  assert_eq "$(jq -c .lines <<<"$js")" "$(jq -c .lines <<<"$c")" || { _gw_teardown; return 1; }
  assert_eq "$(jq -c .warnings <<<"$js")" "$(jq -c .warnings <<<"$c")" || { _gw_teardown; return 1; }
  _gw_teardown
}


# ONE LINE OF THE JOURNAL, as the gateway writes it. A selector line is a request that got an account; an LCP line is one
# that got an account by the other binding; a refusal is the 400 line, which names neither model nor session.
_gwc_line() { printf '%s\n' "$1" >>"$T/journal.log"; }
_gwc_sel() { # <ts> <request id> <session> [model]
  local m=""
  [ -z "${4:-}" ] || m=" model=$4"
  _gwc_line "[$1] [$2] [info ] [selector.go:1190] session-affinity: cache hit | session=$3 auth=AUTH provider=mixed$m"
}
_gwc_lcp() { # <ts> <request id> <session> [model]
  local m=""
  [ -z "${4:-}" ] || m=" model=$4"
  _gwc_line "[$1] [$2] [info ] [selector.go:1394] session-affinity: LCP cache miss, new binding | session=$3 auth=AUTH provider=mixed$m"
}
_gwc_refused() { # <ts> <request id>
  _gwc_line "[$1] [$2] [warn ] [gin_logger.go:106] 400 |           2ms |       127.0.0.1 | POST    \"/v1/messages\""
}

# A process of this user in the fixture process table: its parent, its program name, its folder (its cwd), the unit it runs in
# ("-" for none) and its environment items.
_gwc_proc() { # <pid> <ppid> <program> <folder> <unit or -> [env item...]
  local pid="$1" ppid="$2" prog="$3" folder="$4" unit="$5" item d="$T/proc/$1"
  shift 5
  mkdir -p "$d" "$folder"
  printf '%s (%s) S %s 1 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0\n' "$pid" "$prog" "$ppid" >"$d/stat"
  printf '%s\n' "$prog" >"$d/comm"
  if [ "$unit" = - ]; then printf '0::/user.slice/user-1000.slice/session-2.scope\n' >"$d/cgroup"
  else printf '0::/user.slice/user-1000.slice/user@1000.service/app.slice/%s\n' "$unit" >"$d/cgroup"; fi
  ln -sfn "$folder" "$d/cwd"
  : >"$d/environ"
  for item in "$@"; do printf '%s\0' "$item" >>"$d/environ"; done
}
# A Claude Code process in the fixture process table: its argv (--settings and --model as its launch gave them) and its
# environment items. The argv is what cel reads for the launch's own --settings and model.
_gwc_claude() { # <pid> <folder> <--settings json or ""> <--model or ""> [env item...]
  local pid="$1" folder="$2" settings="$3" model="$4" a=(claude)
  _gwc_proc "$1" 1 claude "$2" - "${@:5}"
  [ -z "$settings" ] || a+=(--settings "$settings")
  [ -z "$model" ] || a+=(--model "$model")
  printf '%s\0' "${a[@]}" >"$T/proc/$pid/cmdline"
}
# A connection to the gateway's port held by a process, as the TCP table (ss -tnpH) shows it.
_gwc_connect() { # <pid> <program>
  printf 'ESTAB 0 0 127.0.0.1:%s 127.0.0.1:%s users:(("%s",pid=%s,fd=7))\n' "$((40000 + $1 % 20000))" "$(gateway_port)" "$2" "$1" >>"$T/ss.out"
}
# A row of `cel agent list --json` for a live agent of the given pid (a fixture pid: the look reads no more than its number).
_gwc_row() { # <name> <pid>
  jq -nc --arg n "$1" --argjson p "$2" '{name: $n, agent: "pi", backend: "rex", pid: $p, pane_id: ("rex/s/" + $n)}'
}
