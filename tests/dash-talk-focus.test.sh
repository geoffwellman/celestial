# shellcheck shell=bash
# The daemon uses a dedicated bearer. No browser headers, provider key or real voice service.
source "$CEL_ROOT/tests/lib/talk-fixture.sh"

_ff_boot() {
  FF_PEER="$(printf "%064d" 42)"
  TK_FOCUS_SHA256="$(printf %s "$FF_PEER" | sha256sum | cut -d' ' -f1)" _tk_boot || return 1
  [ -n "$TOKEN" ] || return 1
}
_ff() { TK_SCRIPT=1 _tk_post "focus/$1" "$2" -H "Authorization: Bearer $FF_PEER"; }

test_focus_talk_is_off_until_configured() {
  _tk_boot
  FF_PEER="$(printf "%064d" 42)"
  assert_eq "$(_ff grant "$TK_OWNER")" 403
  _tk_down
}

test_focus_talk_requires_the_peer_and_only_grants_lead_talks() {
  _ff_boot
  local b='{"ws":"alpha","product":"widget"}'
  assert_eq "$(TK_SCRIPT=1 _tk_post focus/grant "$b")" 403
  assert_eq "$(FF_PEER="${FF_PEER%?}0" _ff grant "$b")" 403
  # the daemon bearer does not stand in for the dashboard's CSRF token
  assert_eq "$(TOKEN='' _ff grant "$b")" 403
  assert_eq "$(_ff grant '{"ws":"alpha","product":"widget","to":"core"}')" 400
  assert_eq "$(_ff grant '{"ws":"alpha","product":"widget","provider":"qwen"}')" 400
  local dash; dash="$(_tk_grant)"
  assert_eq "$(_ff end "{\"session\":\"$dash\"}")" 404
  _tk_down
}

test_focus_talk_native_live_session_and_one_lead_handoff() {
  _ff_boot
  assert_eq "$(_ff grant '{"ws":"alpha","product":"widget"}')" 200 || return 1
  local id; id="$(jq -r .session "$T/out")"
  ! grep -qF "$TK_KEY" "$T/out" || return 1
  jq -e '.connect.token == "auth_tokens/stand-in-token" and .test == false and .to == "lead" and .budget.cap == 20' "$T/out" || return 1
  jq -e '.body.uses == 1 and .body.newSessionExpireTime < .body.expireTime' "$T/google.log" || return 1
  node --input-type=module - "$T/out" <<'JS' || return 1
import { readFileSync } from 'node:fs';
const {connect} = JSON.parse(readFileSync(process.argv[2]));
const ws = new WebSocket(`${connect.url}?access_token=${encodeURIComponent(connect.token)}`);
const timeout = setTimeout(() => process.exit(1), 5000);
ws.onopen = () => ws.send(JSON.stringify({setup: {model: `models/${connect.model}`}}));
ws.onmessage = async ({data}) => {
  if (JSON.parse(typeof data === 'string' ? data : await data.text()).setupComplete) {
    clearTimeout(timeout); ws.close();
  }
};
JS
  assert_eq "$(_ff tool "{\"session\":\"$id\",\"calls\":[{\"id\":\"1\",\"name\":\"draft_item\",\"args\":{\"title\":\"Magic link sign-in\",\"why\":\"Lost passwords\"}}]}")" 200
  local end="{\"session\":\"$id\",\"transcript\":[{\"who\":\"owner\",\"text\":\"Can we drop passwords?\"}]}"
  assert_eq "$(_ff alive "$end")" 200
  assert_eq "$(_tk_post end "$end")" 404
  assert_eq "$(_ff resume "{\"session\":\"$id\",\"handle\":\"handle-one\"}")" 200
  assert_eq "$(jq -r .connect.token "$T/out")" auth_tokens/stand-in-resume-1
  assert_eq "$(_ff end "$end")" 200
  assert_eq "$(_ff end "$end")" 200
  jq -se '[.[] | select(.to == "widget-lead")] | length == 1 and (.[0].message | contains("Magic link sign-in") and contains("Owner: Can we drop passwords?"))' "$T/inbox/alpha.jsonl" || return 1
  _tk_down
}

test_focus_talk_shares_the_dashboard_cap() {
  _ff_boot
  # Leave room for two ten-minute grants in the default USD 20 ledger.
  mkdir -p "$T/state/talk"
  printf '{"month":"%s","usd":19.5}\n' "$(date -u +%Y-%m)" > "$T/state/talk/spend.jsonl"
  local b='{"ws":"alpha","product":"widget"}'
  assert_eq "$(_ff grant "$b")" 200
  assert_eq "$(_tk_post grant "$TK_OWNER")" 200
  assert_eq "$(jq -r .budget.used "$T/out")" 19.96
  assert_eq "$(_ff grant "$b")" 402
  assert_eq "$(_tk_post grant "$TK_OWNER")" 402
  _tk_down
}
