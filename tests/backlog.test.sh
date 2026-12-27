# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/backlog.sh"
source "$CEL_ROOT/tests/lib/launch-mirror.sh"
# A writing verb run as an agent is checked against its launch: every call
# gets one carrying exactly its identity, unless a test builds its own.
launch_mirror_wrap cmd_backlog

HA=1111111111111111111111111111111111111111
HB=2222222222222222222222222222222222222222

_bl_fixture() { # [extra workspace.yaml lines]
  T="$(mktemp -d)"; W="$T/ws"; launch_mirror_at "$T/proc"
  mkdir -p "$W"
  cat > "$W/workspace.yaml" <<EOS
name: alpha
products:
  - name: shop
    repos: [web, api]
repos:
  - name: web
    url: git@github.com:someone/web.git
  - name: api
    url: git@github.com:someone/api.git
${1:-}
EOS
  # The forge's word on a PR's head: $T/head-<repo>-<n>.
  forge_pr_view() { local h; h="$(cat "$T/head-$2-$3" 2>/dev/null)" || return 1; printf '{"number":%s,"head_sha":"%s"}\n' "$3" "$h"; }
}
# A second product, tools (an implicit one: its own repo).
TOOLS='  - name: tools
    url: git@github.com:someone/tools.git'
_F() { printf '%s/.cel/products/%s/backlog.yaml' "$W" "${1:-shop}"; }
# A person's own shell (no agent role); the shop lead agent; shop's builder;
# any agent role, product and mailbox.
_b() { ( cd "$W" && cmd_backlog "$@" ) 2>&1; }
_as() { local role="$1" product="$2" box="$3"; shift 3
  ( cd "$W" && export CEL_ROLE="$role" CEL_PRODUCT="$product" CEL_INBOX_ME="$box" && cmd_backlog "$@" ) 2>&1; }
_lead() { _as lead shop shop-lead "$@"; }
_orch() { _as solo shop shop-orch "$@"; }
_item() { _b show "$1" --product "${2:-shop}" --json; }
_crit() { printf -- '- {text: "%s"}\n' "$@" > "$T/crit.yaml"; printf '%s' "$T/crit.yaml"; }
# An item made ready to build by the owner.
_ready_item() { _b add --title "$1" --acceptance-file "$(_crit "it works")" >/dev/null; _b ready "$2" >/dev/null; }

test_backlog_items_round_trip() {
  _bl_fixture
  printf 'Who: people signing in.\nIn scope: "yes", no, on, null, 2026-12-06 and 1e5.\n  indented line\n' > "$T/why.md"
  cat > "$T/acc.yaml" <<'EOS'
criteria:
  - { text: "A link mailed to a known address signs in once", evidence: "test auth::signs_in_once" }
  - { id: x9, text: "yes", evidence: "on" }
  - { text: "2026-12-06: an expired link says so" }
EOS
  local title='Sign in: a "magic" link #1 - ✓' out
  out="$(_b add --title "$title" --why-file "$T/why.md" --acceptance-file "$T/acc.yaml")"
  assert_contains "$out" "b1 added to shop's backlog: proposed, rank 1"
  head -1 "$(_F)" | grep -q '^# shop backlog - written by cel backlog only'
  local got; got="$(_item b1)"
  assert_eq "$(jq -r .title <<<"$got")" "$title"
  assert_eq "$(jq -r .why <<<"$got")" "$(cat "$T/why.md")"
  assert_eq "$(jq -c .acceptance <<<"$got")" \
    '[{"id":"a1","text":"A link mailed to a known address signs in once","evidence":"test auth::signs_in_once"},{"id":"x9","text":"yes","evidence":"on"},{"id":"a3","text":"2026-12-06: an expired link says so","evidence":null}]'
  assert_eq "$(jq -c '[.id, .rank, .status, .ready, .assignee, .builder, .prs, .verdict, .rev, .url]' <<<"$got")" \
    '["b1",1,"proposed",null,null,null,[],null,1,null]'
  # Every later write keeps what it does not touch, byte for byte.
  _b add --title "Second" >/dev/null
  _b ready b1 >/dev/null
  _orch take b1 >/dev/null
  _orch link b1 --pr web#12 >/dev/null
  _orch built b1 >/dev/null
  printf '%s' "$HA" > "$T/head-web-12"
  printf 'screenshot\n' > "$T/proof.txt"
  _b accept b1 --pr web#12 --head "$HA" --evidence "$T/proof.txt" --note "meets a1-a3" >/dev/null
  got="$(_item b1)"
  assert_eq "$(jq -r .title <<<"$got")" "$title"
  assert_eq "$(jq -r .why <<<"$got")" "$(cat "$T/why.md")"
  assert_eq "$(jq -c '.acceptance | map(.id)' <<<"$got")" '["a1","x9","a3"]'
  assert_eq "$(jq -c '[.status, .ready.by, .builder, .prs, .verdict.result, .verdict.by, .verdict.heads, .verdict.note, .rev]' <<<"$got")" \
    "[\"accepted\",\"owner\",\"shop-orch\",[{\"repo\":\"web\",\"number\":12,\"url\":null}],\"accepted\",\"owner\",{\"web#12\":\"$HA\"},\"meets a1-a3\",6]"
  assert_eq "$(jq -c '.verdict.evidence' <<<"$got")" "[{\"path\":\"$(realpath "$T/proof.txt")\",\"sha256\":\"$(sha256sum "$T/proof.txt" | cut -d' ' -f1)\"}]"
  # The backend's own read agrees with the verb's.
  assert_eq "$(backlog_op get "$W" shop '{"id":"b1"}' | jq -c 'del(.updated_at)')" "$(jq -c 'del(.updated_at)' <<<"$got")"
  assert_eq "$(backlog_op caps "$W" shop | jq -c .)" '{"version":1,"cas":"native","rank":"native","links":"stored","acceptance":"structured"}'
  # One audit line a write; the cache holds the last list.
  assert_eq "$(jq -r .op "$W/.cel/products/shop/backlog.log.jsonl" | tr '\n' ' ')" "create create update update link update update "
  assert_eq "$(jq -c '[.backend, (.items | map(.id))]' "$W/.cel/products/shop/backlog.cache.json")" '["file",["b1","b2"]]'
  rm -rf "$T"
}

test_backlog_concurrent_writers_lose_no_item() {
  _bl_fixture
  local i pids=()
  for i in $(seq 1 12); do
    ( cd "$W" && "$CEL_ROOT/bin/cel" backlog add --title "item $i" >/dev/null 2>"$T/err.$i" ) & pids+=("$!")
  done
  for i in "${pids[@]}"; do wait "$i"; done
  cat "$T"/err.* >&2
  local doc; doc="$(_b list --json)"
  assert_eq "$(jq length <<<"$doc")" 12
  assert_eq "$(jq -c '[.[].title] | sort' <<<"$doc")" "$(for i in $(seq 1 12); do printf 'item %s\n' "$i"; done | jq -Rsc 'split("\n")[:-1] | sort')"
  assert_eq "$(jq -c '[.[].id] | sort_by(.[1:] | tonumber)' <<<"$doc")" '["b1","b2","b3","b4","b5","b6","b7","b8","b9","b10","b11","b12"]'
  assert_eq "$(jq -c '[.[].rank]' <<<"$doc")" '[1,2,3,4,5,6,7,8,9,10,11,12]'
  assert_eq "$(yq -r .next "$(_F)")" 13
  assert_eq "$(wc -l < "$W/.cel/products/shop/backlog.log.jsonl")" 12
  [ -z "$(find "$W/.cel/products/shop" -name 'backlog.yaml.tmp.*')" ]
  rm -rf "$T"
}

# A write sends the rev it read; an item changed in between is a conflict,
# and nothing is written.
test_backlog_stale_rev_is_a_conflict() {
  _bl_fixture
  _b add --title "one" >/dev/null
  _b add --title "two" >/dev/null
  local before rc=0
  _b rank b2 1 >/dev/null     # b2 is now rev 2
  before="$(sha256sum < "$(_F)")"
  backlog_op update "$W" shop '{"id":"b2","rev":1,"set":{"title":"stale"},"by":"owner"}' >/dev/null 2>"$T/err" || rc=$?
  assert_eq "$rc" 3
  assert_contains "$(cat "$T/err")" "b2 changed since it was read (rev 1, now 2)"
  assert_eq "$(sha256sum < "$(_F)")" "$before"
  rc=0; backlog_op update "$W" shop '{"id":"b9","rev":1,"set":{}}' >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 2
  rc=0; backlog_op update "$W" shop '{"id":"b1","rev":1,"set":{"rev":7}}' >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 4
  rm -rf "$T"
}

test_backlog_corrupt_file_is_refused_not_overwritten() {
  _bl_fixture
  _b add --title "one" >/dev/null
  _b list >/dev/null            # the cache now holds b1
  local f out before
  f="$(_F)"
  # Not YAML at all.
  printf 'items: [\n  - id: b1\n' > "$f"; before="$(sha256sum < "$f")"
  if out="$(_b add --title "two")"; then echo "a write over a broken file succeeded"; return 1; fi
  assert_contains "$out" "is not one YAML document - nothing read or written"
  assert_contains "$out" "cel backlog add: the file backend refused it (the reason is above) - nothing recorded"
  assert_eq "$(sha256sum < "$f")" "$before"
  # YAML, but not a backlog: two items share an id.
  printf 'product: shop\nnext: 3\nitems:\n' > "$f"
  for i in 1 1; do
    printf '  - {id: b%s, title: t, why: null, acceptance: [], rank: null, status: proposed, ready: null, assignee: null, builder: null, prs: [], verdict: null, rev: 1, created_at: x, updated_at: x}\n' "$i" >> "$f"
  done
  before="$(sha256sum < "$f")"
  if out="$(_b rank b1 1)"; then echo "a write over a non-backlog succeeded"; return 1; fi
  assert_contains "$out" "is not a backlog (the id b1 appears twice)"
  if out="$(_b add --title "three")"; then echo "add over a non-backlog succeeded"; return 1; fi
  assert_eq "$(sha256sum < "$f")" "$before"
  # Another product's file, or an unknown status: still refused.
  printf 'product: other\nnext: 1\nitems: []\n' > "$f"
  if out="$(_b add --title "four")"; then echo "a file naming another product was written"; return 1; fi
  assert_contains "$out" 'product: is "other", not "shop"'
  # A read shows the cache, and says how old it is.
  out="$(_b list)"
  assert_contains "$out" "the file backend did not answer for shop - showing the cache from"
  assert_contains "$out" "b1"
  rm -f "$W/.cel/products/shop/backlog.cache.json"
  if out="$(_b list)"; then echo "a broken file with no cache read as a list"; return 1; fi
  assert_contains "$out" "there is no cache - nothing to show"
  rm -rf "$T"
}

test_backlog_unknown_backend_is_refused() {
  _bl_fixture
  local out
  # Per product.
  sed -i 's/^    repos: \[web, api\]$/    repos: [web, api]\n    backlog: { backend: jira }/' "$W/workspace.yaml"
  if out="$(_b list)"; then echo "an unknown backend listed"; return 1; fi
  assert_contains "$out" "shop's backlog backend is 'jira' (products[shop].backlog.backend in workspace.yaml), and this cel has only: file - nothing read or written"
  if out="$(_b add --title x)"; then echo "an unknown backend took a write"; return 1; fi
  assert_contains "$out" "backend is 'jira'"
  [ ! -e "$W/.cel" ]
  rm -rf "$T"
  # The workspace default, and a value that is not a mapping.
  _bl_fixture 'backlog: { backend: linear }'
  if out="$(_b add --title x)"; then echo "a workspace default of linear took a write"; return 1; fi
  assert_contains "$out" "backend is 'linear' (backlog.backend in workspace.yaml)"
  rm -rf "$T"
  _bl_fixture 'backlog: file'
  if out="$(_b list)"; then echo "backlog: file (not a mapping) listed"; return 1; fi
  assert_contains "$out" "shop's backlog is not a mapping (want: backend: file)"
  [ ! -e "$W/.cel" ]
  rm -rf "$T"
  # --all says each refusal and lists the rest.
  _bl_fixture "$TOOLS
backlog: { backend: linear }"
  sed -i 's/^    repos: \[web, api\]$/    repos: [web, api]\n    backlog: { backend: file }/' "$W/workspace.yaml"
  _b add --title "kept" --product shop >/dev/null
  local rc=0
  out="$( (cd "$W" && cmd_backlog list --all --json) 2>"$T/err")" || rc=$?
  assert_eq "$rc" 1    # a partial answer (b237): the refused product is named and the status says so
  assert_eq "$(jq -c 'map([.product, .id])' <<<"$out")" '[["shop","b1"]]'
  assert_contains "$(cat "$T/err")" "tools's backlog backend is 'linear'"
  rm -rf "$T"
}

# workspace.local.yaml cannot move a product's backlog: the backend is the
# committed file's.
test_backlog_backend_ignores_the_local_overlay() {
  _bl_fixture
  printf 'products:\n  - name: shop\n    backlog: { backend: jira }\n' > "$W/workspace.local.yaml"
  assert_eq "$(backlog_backend "$W" shop)" file
  rm -rf "$T"
}

# A long backlog still lists as JSON and still refreshes its cache: past
# 128 KiB, a backlog handed to jq as one argument fails with "Argument list
# too long" - the dashboard showed the product's backlog as unavailable, and
# the cache it falls back on was never written.
test_backlog_list_json_lists_a_backlog_longer_than_one_argument() {
  _bl_fixture
  local why i out cache="$W/.cel/products/shop/backlog.cache.json"
  why="$(head -c 6000 /dev/zero | tr '\0' 'w')"
  for i in $(seq 1 30); do _b add --title "item $i" --product shop --why "$why" >/dev/null; done
  rm -f "$cache"
  out="$( (cd "$W" && cmd_backlog list --all --json) 2>"$T/err")" || { cat "$T/err"; rm -rf "$T"; return 1; }
  assert_eq "$(jq length <<<"$out")" 30 || { rm -rf "$T"; return 1; }
  assert_eq "$(jq '.items | length' "$cache" 2>/dev/null)" 30 || { echo "list wrote no cache"; rm -rf "$T"; return 1; }
  rm -f "$cache"
  _b sync --all >/dev/null
  assert_eq "$(jq '.items | length' "$cache" 2>/dev/null)" 30 || { echo "sync wrote no cache"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_backlog_absent_config_behaves_as_today() {
  _bl_fixture "$TOOLS"
  local out
  assert_eq "$(_b list --product shop)" "shop's backlog has no items"
  assert_eq "$(_b list --all --json)" '[]'
  assert_eq "$(_b list --all)" "no product in workspace 'alpha' has backlog items"
  assert_eq "$(_b next --product tools --json)" null
  assert_eq "$(_b sync --all)" "shop: 0 item(s) from the file backend
tools: 0 item(s) from the file backend"
  if out="$(_b show b1 --product shop)"; then echo "show found an item in an empty backlog"; return 1; fi
  # Nothing was created: no .cel/, no cache, no store.
  [ ! -e "$W/.cel" ] || { find "$W/.cel" >&2; return 1; }
  rm -rf "$T"
}

test_backlog_product_is_resolved_and_checked() {
  _bl_fixture "$TOOLS"
  local out
  if out="$(_b list)"; then echo "listed with two products and no name"; return 1; fi
  assert_contains "$out" "name the product with --product <p> (this workspace has: shop tools)"
  if out="$(_b list --product nope)"; then echo "an unknown product listed"; return 1; fi
  assert_contains "$out" "'nope' is not a product of workspace 'alpha' (it has: shop tools)"
  # An agent's product is its own.
  assert_eq "$(_as solo tools tools-orch list)" "tools's backlog has no items"
  rm -rf "$T"
  _bl_fixture
  assert_eq "$(_b list)" "shop's backlog has no items"   # one product needs no name
  if out="$(_b show 7)"; then echo "a bare number was taken as an id"; return 1; fi
  assert_contains "$out" "'7' is not an item id (b<n>"
  # --workspace names a registered workspace from anywhere; an unknown one says so.
  export CEL_REGISTRY="$T/registry.yaml"
  printf 'workspaces:\n  alpha: {path: %s, remote: null}\n' "$W" > "$CEL_REGISTRY"
  assert_eq "$(cd / && cmd_backlog list --workspace alpha 2>&1)" "shop's backlog has no items"
  if out="$( (cd / && cmd_backlog list --workspace nope) 2>&1)"; then echo "an unknown workspace listed"; return 1; fi
  assert_contains "$out" "workspace 'nope' is not in the registry"
  rm -rf "$T"
}

# THE SEAT, row by row: who may add, edit, rank, assign, drop, ready, accept, reject.
test_backlog_seat_verbs_belong_to_the_lead_seat() {
  _bl_fixture
  local out
  # With no people: a person's shell is the owner.
  assert_contains "$(_b add --title one)" "b1 added"
  assert_eq "$(jq -r '.by' "$W/.cel/products/shop/backlog.log.jsonl")" owner
  # The product's lead agent.
  assert_contains "$(_lead add --title two)" "b2 added"
  _lead edit b2 --acceptance-file "$(_crit a b)" >/dev/null
  assert_contains "$(_lead ready b2)" "criteria signed off by shop-lead"
  # Every other role, for every seat verb.
  local verb
  for verb in "add --title x" "edit b1 --title x" "rank b1 2" "assign b1 --to shop-orch" "drop b1 --why x" "ready b1" \
              "accept b1 --pr web#1 --head $HA" "reject b1 --pr web#1 --head $HA --note x"; do
    # shellcheck disable=SC2086 # the verb's words
    if out="$(_orch $verb)"; then echo "the builder ran $verb"; return 1; fi
    assert_contains "$out" "only shop's lead seat (shop-lead, or a person holding product-lead for shop, or an owner) does this - this process is CEL_ROLE=solo"
    # shellcheck disable=SC2086
    if out="$(_as core "" root $verb)"; then echo "core ran $verb"; return 1; fi
    assert_contains "$out" "cel backlog: core does not edit a product's backlog - ask shop-lead"
    # shellcheck disable=SC2086
    if out="$(_as lead tools tools-lead $verb --product shop)"; then echo "another product's lead ran $verb"; return 1; fi
    assert_contains "$out" "this agent belongs to product 'tools', not 'shop'"
  done
  if out="$(_as member shop shop-qa1 add --title x)"; then echo "a member added"; return 1; fi
  assert_contains "$out" "this process is CEL_ROLE=member"
  if out="$(_as lead shop shop-orch add --title x)"; then echo "a lead with another mailbox added"; return 1; fi
  assert_contains "$out" "this agent's mailbox is shop-orch, not shop-lead"
  assert_eq "$(_b list --json | jq length)" 2
  rm -rf "$T"
}

test_backlog_seat_with_people_follows_me_and_roles() {
  _bl_fixture 'people:
  - { id: sam, login: sam-example, roles: [owner] }
  - { id: jo, login: jo-example, products: { shop: [product-lead] } }
  - { id: kim, login: kim-example, products: { shop: [qa] } }'
  local out
  if out="$(_b add --title x)"; then echo "a login with no me: added"; return 1; fi
  assert_contains "$out" "a process with no agent role is not the owner when people: is declared and this login has no me:"
  printf 'me: jo\n' > "$W/workspace.local.yaml"
  _b add --title "by jo" >/dev/null
  printf 'me: sam\n' > "$W/workspace.local.yaml"
  _b add --title "by sam" >/dev/null
  assert_eq "$(jq -r .by "$W/.cel/products/shop/backlog.log.jsonl" | tr '\n' ',')" "jo,sam (owner),"
  printf 'me: kim\n' > "$W/workspace.local.yaml"
  if out="$(_b add --title x)"; then echo "a qa person added"; return 1; fi
  assert_contains "$out" "kim holds neither product-lead for shop nor owner"
  rm -rf "$T"
}

# THE BUILDER, row by row, and the lifecycle it moves.
test_backlog_builder_verbs_and_lifecycle() {
  _bl_fixture
  local out
  _b add --title "one" --acceptance-file "$(_crit "c1")" >/dev/null
  # take refuses an item nobody signed off.
  if out="$(_orch take b1)"; then echo "took a proposed item"; return 1; fi
  assert_contains "$out" "cel backlog take: b1 is proposed, not ready - shop-lead has not signed off its criteria"
  # ready needs criteria.
  _b add --title "two" >/dev/null
  if out="$(_b ready b2)"; then echo "readied an item with no criteria"; return 1; fi
  assert_contains "$out" "b2 has no acceptance criteria to sign off"
  _b ready b1 >/dev/null
  # Builder verbs: a person, the lead and other products' agents are refused.
  local verb
  for verb in "take b1" "link b1 --pr web#3" "built b1" "release b1 --why x"; do
    # shellcheck disable=SC2086
    if out="$(_b $verb)"; then echo "a person ran $verb"; return 1; fi
    assert_contains "$out" "only shop's builder (shop-orch or one of its lanes) does this, and this process carries no agent role"
    # shellcheck disable=SC2086
    if out="$(_lead $verb)"; then echo "the lead ran $verb"; return 1; fi
    assert_contains "$out" "this process is CEL_ROLE=lead"
    # shellcheck disable=SC2086
    if out="$(_as solo tools tools-orch $verb --product shop)"; then echo "another product's builder ran $verb"; return 1; fi
    assert_contains "$out" "this agent belongs to product 'tools', not 'shop'"
  done
  # An item assigned to a lane is that lane's.
  _b assign b1 --to shop-ui >/dev/null
  if out="$(_orch take b1)"; then echo "took another builder's item"; return 1; fi
  assert_contains "$out" "b1 is assigned to shop-ui, not shop-orch"
  assert_contains "$(_as solo shop shop-ui next)" "b1  one"
  assert_contains "$(_orch next)" "nothing in shop's backlog is ready for shop-orch"
  assert_contains "$(_as solo shop shop-ui take b1)" "b1 is shop-ui's to build"
  if out="$(_orch link b1 --pr web#3)"; then echo "linked another builder's item"; return 1; fi
  assert_contains "$out" "b1 is shop-ui's to build, not shop-orch's"
  if out="$(_as solo shop shop-ui built b1)"; then echo "built with no PR"; return 1; fi
  assert_contains "$out" "b1 has no linked PR"
  if out="$(_as solo shop shop-ui link b1 --pr tools#3)"; then echo "linked another product's repo"; return 1; fi
  assert_contains "$out" "tools is not one of shop's repos (web api)"
  _as solo shop shop-ui link b1 --pr web#3 >/dev/null
  _as solo shop shop-ui link b1 --pr web#3 >/dev/null   # twice is once
  _as solo shop shop-ui link b1 --pr api#4 >/dev/null
  assert_eq "$(_item b1 | jq -c '[.prs[] | "\(.repo)#\(.number)"]')" '["web#3","api#4"]'
  assert_contains "$(_as solo shop shop-ui release b1 --why "blocked on api")" "b1 is ready again"
  assert_eq "$(_item b1 | jq -c '[.status, .builder]')" '["ready",null]'
  _as solo shop shop-ui take b1 >/dev/null
  assert_contains "$(_as solo shop shop-ui built b1)" "b1 is built - ask shop-lead to judge it"
  # The seat may not drop what is landed, or take what is dropped.
  _b drop b2 --why "not needed" >/dev/null
  assert_eq "$(_item b2 | jq -c '[.status, .rank]')" '["dropped",null]'
  if out="$(_b drop b2 --why again)"; then echo "dropped twice"; return 1; fi
  assert_contains "$out" "b2 is dropped - drop takes an item that is proposed or ready"
  rm -rf "$T"
}

test_backlog_agent_that_shed_its_role_is_refused() {
  _bl_fixture
  _ready_item one b1
  # The launch says solo for shop; the process unset CEL_ROLE.
  # (A subshell's $PPID is the test shell's parent: where the check starts.)
  mkdir -p "$CEL_PROC_DIR/$PPID"
  printf 'CEL_ROLE=solo\0CEL_PRODUCT=shop\0CEL_INBOX_ME=shop-orch\0' > "$CEL_PROC_DIR/$PPID/environ"
  printf '%s (bash) S 1 1 1' "$PPID" > "$CEL_PROC_DIR/$PPID/stat"
  local out
  if out="$( (cd "$W" && unset CEL_ROLE && CEL_PRODUCT=shop CEL_INBOX_ME=shop-orch _launch_unmirrored_cmd_backlog take b1) 2>&1)"; then
    echo "an agent that shed its role took an item"; return 1
  fi
  assert_contains "$out" "this process says CEL_ROLE=<unset> but its launch says CEL_ROLE=solo"
  # ...and no seat verb treats it as a person.
  if out="$( (cd "$W" && unset CEL_ROLE && _launch_unmirrored_cmd_backlog add --title x) 2>&1)"; then
    echo "an agent that shed its role added as the owner"; return 1
  fi
  assert_contains "$out" "this process is CEL_ROLE=solo"
  rm -rf "$T"
}

# A CUT ANCESTRY: an agent that unset CEL_ROLE and detached from its launch
# (setsid, reparented to init) has no launch above it, so cel_agent_role
# finds no role. If it kept any of its identity it is refused, never taken
# for a person; if it shed everything, the verb cannot tell it from one - so
# the guard refuses the seat's and builder's verbs to agents by role,
# whatever wraps them.
test_backlog_detached_agent_is_not_a_person() {
  _bl_fixture
  _ready_item one b1
  # The launch above this process carries no role: init is its parent.
  mkdir -p "$CEL_PROC_DIR/$PPID"
  : > "$CEL_PROC_DIR/$PPID/environ"
  printf '%s (bash) S 1 1 1' "$PPID" > "$CEL_PROC_DIR/$PPID/stat"
  local out v
  for v in CEL_PRODUCT=shop CEL_INBOX_ME=shop-orch CEL_TEAM_MEMBER=shop-login-qa; do
    if out="$( (cd "$W" && unset CEL_ROLE && export "${v?}" && _launch_unmirrored_cmd_backlog ready b1) 2>&1)"; then
      echo "a detached agent with $v and no role signed off as a person"; return 1
    fi
    assert_contains "$out" "this process carries $v but no agent role - an agent acts as the one it was launched as, never as a person; nothing recorded"
    if out="$( (cd "$W" && unset CEL_ROLE && export "${v?}" && _launch_unmirrored_cmd_backlog drop b1 --why x) 2>&1)"; then
      echo "a detached agent with $v dropped as a person"; return 1
    fi
  done
  assert_eq "$(_item b1 | jq -c '[.status, .ready.by]')" '["ready","owner"]'
  # Shed of everything it is a person to cel backlog; the guard is what
  # refuses it, in every wrapper.
  (
    source "$CEL_ROOT/lib/guard.sh"
    local c r
    for r in solo orchestrator root core other; do
      for c in 'env -u CEL_ROLE setsid -f cel backlog ready b1' 'env -i setsid cel backlog accept b1 --pr web#1 --head x' \
               'nohup cel backlog add --title x' 'bash -c "cel backlog drop b1 --why x"'; do
        case "$(guard_classify "$r" "$c")" in deny*) ;; *) echo "the guard let $r run: $c"; exit 1 ;; esac
      done
    done
  )
  rm -rf "$T"
}

# New criteria are not the ones signed off: editing them on an item past
# proposed puts it back to proposed with its sign-off cleared, and says so.
test_backlog_editing_criteria_clears_the_sign_off() {
  _bl_fixture
  local out
  _ready_item one b1
  _orch take b1 >/dev/null
  _b edit b1 --title "one, renamed" >/dev/null
  assert_eq "$(_item b1 | jq -c '[.status, .ready.by]')" '["building","owner"]'
  _b edit b1 --acceptance-file "$(_crit "it works")" >/dev/null    # the same criteria
  assert_eq "$(_item b1 | jq -c '[.status, .ready.by]')" '["building","owner"]'
  out="$(_b edit b1 --acceptance-file "$(_crit "it works" "it is fast")")"
  assert_contains "$out" "b1 edited (proposed) - its acceptance changed, so its sign-off is cleared"
  assert_eq "$(_item b1 | jq -c '[.status, .ready, (.acceptance | map(.text))]')" '["proposed",null,["it works","it is fast"]]'
  assert_eq "$(tail -1 "$W/.cel/products/shop/backlog.log.jsonl" | jq -c '[.op, .note, .set]')" \
    '["update","acceptance changed: the sign-off is cleared (it was building)",["acceptance","ready","status"]]'
  if out="$(_orch built b1)"; then echo "built an item whose criteria were never signed off"; return 1; fi
  assert_contains "$(_b ready b1)" "b1 is ready to build"
  rm -rf "$T"
}

test_backlog_accept_judges_the_current_head() {
  _bl_fixture
  local out
  _ready_item one b1
  _orch take b1 >/dev/null
  _orch link b1 --pr web#12 >/dev/null
  _orch link b1 --pr api#5 >/dev/null
  if out="$(_b accept b1 --pr web#12 --head "$HA")"; then echo "accepted an item still building"; return 1; fi
  assert_contains "$out" "b1 is building - accept takes an item that is built"
  _orch built b1 >/dev/null
  printf '%s' "$HB" > "$T/head-web-12"; printf '%s' "$HA" > "$T/head-api-5"
  if out="$(_b accept b1 --pr web#12 --head "$HA" --pr api#5 --head "$HA")"; then echo "accepted a stale head"; return 1; fi
  assert_contains "$out" "cel backlog accept: --head 111111111111 is not web#12's current head (222222222222) - judge the current head. Nothing recorded"
  if out="$(_b accept b1 --pr web#12 --head abc123)"; then echo "accepted a short sha"; return 1; fi
  assert_contains "$out" "--head must be a full 40-character lowercase commit SHA"
  if out="$(_b accept b1 --pr web#12 --head "$HB")"; then echo "accepted naming one of two PRs"; return 1; fi
  assert_contains "$out" "accept judges the whole item - name every linked PR (b1: web#12, api#5)"
  if out="$(_b accept b1 --pr web#99 --head "$HB")"; then echo "accepted an unlinked PR"; return 1; fi
  assert_contains "$out" "web#99 is not linked to b1"
  if out="$(_b reject b1 --pr web#12 --head "$HB")"; then echo "rejected with no note"; return 1; fi
  assert_contains "$out" "--note <text> is required"
  rm -f "$T/head-web-12"
  if out="$(_b reject b1 --pr web#12 --head "$HB" --note x)"; then echo "judged a PR its forge could not show"; return 1; fi
  assert_contains "$out" "could not read web#12's head from its forge - nothing recorded"
  printf '%s' "$HB" > "$T/head-web-12"
  assert_eq "$(_item b1 | jq -r .status)" built
  _b reject b1 --pr web#12 --head "$HB" --note "a2 fails" >/dev/null
  assert_eq "$(_item b1 | jq -c '[.status, .verdict.result, .verdict.heads, .verdict.note]')" "[\"rejected\",\"rejected\",{\"web#12\":\"$HB\"},\"a2 fails\"]"
  _orch built b1 >/dev/null
  _b accept b1 --pr web#12 --head "$HB" --pr api#5 --head "$HA" >/dev/null
  assert_eq "$(_item b1 | jq -c '[.status, .verdict.result, .verdict.heads]')" "[\"accepted\",\"accepted\",{\"web#12\":\"$HB\",\"api#5\":\"$HA\"}]"
  rm -rf "$T"
}

test_backlog_ranks_stay_unique_and_gapless() {
  _bl_fixture
  local t
  for t in a b c; do _b add --title "$t" >/dev/null; done
  _b rank b3 1 >/dev/null
  assert_eq "$(_b list --json | jq -c 'map([.id, .rank])')" '[["b3",1],["b1",2],["b2",3]]'
  _b add --title d --rank 2 >/dev/null
  assert_eq "$(_b list --json | jq -c 'map([.id, .rank])')" '[["b3",1],["b4",2],["b1",3],["b2",4]]'
  _b drop b4 --why x >/dev/null
  assert_eq "$(_b list --json | jq -c 'map([.id, .rank])')" '[["b3",1],["b1",2],["b2",3]]'
  _b rank b2 9 >/dev/null
  assert_eq "$(_b list --json | jq -c 'map([.id, .rank])')" '[["b3",1],["b1",2],["b2",3]]'
  assert_eq "$(_b list --done --json | jq -c 'map([.id, .rank])')" '[["b4",null]]'
  assert_eq "$(_b list --status dropped --json | jq -c 'map(.id)')" '["b4"]'
  assert_contains "$(_b list)" "  b3   1   proposed  c"
  if out="$(_b list --status nope)"; then echo "listed a status that does not exist"; return 1; fi
  assert_contains "$out" "'nope' is not a status"
  rm -rf "$T"
}

# --- b96: done items leave the working list for a kept archive ---------------

# The clock the verbs read is set back while BL_AGO says so (each test is its
# own process, so it cannot leak into a neighbour).
_backlog_now() {
  if [ -n "${BL_AGO:-}" ]; then date -u -d "$BL_AGO ago" +%Y-%m-%dT%H:%M:%SZ; else date -u +%Y-%m-%dT%H:%M:%SZ; fi
}
# An item taken, linked, built and accepted on web#<pr> at HA; the accept's
# own answer is returned.
_accepted() { # <id> <pr> [accept args...]
  local id="$1" pr="$2"; shift 2
  _orch take "$id" >/dev/null && _orch link "$id" --pr "web#$pr" >/dev/null && _orch built "$id" >/dev/null || return 1
  printf '%s' "$HA" > "$T/head-web-$pr"
  _b accept "$id" --pr "web#$pr" --head "$HA" "$@"
}

test_backlog_list_shows_open_items_and_counts_done_ones() {
  _bl_fixture
  _b add --title proposed-one >/dev/null
  _ready_item ready-one b2
  _ready_item judged b3
  _accepted b3 12 >/dev/null
  _b add --title dropped-one >/dev/null
  _b drop b4 --why "not now" >/dev/null
  assert_eq "$(_b list --json | jq -c 'map(.id)')" '["b1","b2"]'
  assert_eq "$(_b list --all --json | jq -c 'map(.id)')" '["b1","b2"]'
  assert_contains "$(_b list)" "2 done item(s) not shown - cel backlog list --done"
  assert_eq "$(_b list --done --json | jq -c 'map(.id)')" '["b3","b4"]'
  assert_eq "$(_b list --status dropped --json | jq -c 'map(.id)')" '["b4"]'
  if out="$(_b list --done --status ready)"; then echo "listed --done and --status together"; rm -rf "$T"; return 1; fi
  assert_contains "$out" "cel backlog list: --done and --status both choose statuses - pass one"
  rm -rf "$T"
}

test_backlog_archive_dry_run_then_moves_done_items_whole() {
  _bl_fixture
  _ready_item judged b1
  printf 'the proof\n' > "$T/proof.txt"
  _orch take b1 >/dev/null; _orch link b1 --pr web#12 >/dev/null; _orch built b1 >/dev/null
  printf '%s' "$HA" > "$T/head-web-12"
  _b accept b1 --pr web#12 --head "$HA" --evidence "$T/proof.txt" --note "meets a1" >/dev/null
  _b add --title open-one >/dev/null
  _b add --title dropped-old >/dev/null
  _b drop b3 --why "not now" >/dev/null
  local f="$W/.cel/products/shop/backlog.yaml" arch="$W/.cel/products/shop/backlog.archive.yaml" before snap
  before="$(_item b1 | jq -c 'del(.rank, .updated_at)')"
  snap="$(sha256sum "$f")"
  assert_contains "$(_b archive --older-than 0d --dry-run)" "would archive 2 item(s) of shop: b1, b3"
  assert_eq "$(sha256sum "$f")" "$snap"
  [ ! -e "$arch" ] || { echo "a dry run wrote the archive"; rm -rf "$T"; return 1; }
  assert_contains "$(_b archive --older-than 0d)" "moved 2 item(s) to shop's archive: b1, b3"
  assert_eq "$(_b list --json | jq -c 'map([.id, .rank])')" '[["b2",1]]'
  assert_eq "$(_b list --archived --json | jq -c 'map(.id)')" '["b1","b3"]'
  # Whole: the same item with its verdict, links and evidence. Only the rank and the archived mark differ.
  assert_eq "$(_item b1 | jq -c 'del(.rank, .updated_at, .archived)')" "$before"
  assert_eq "$(_item b1 | jq -c '[.archived, .rank, .verdict.result, .verdict.note, (.prs | length), (.verdict.evidence | length)]')" '[true,null,"accepted","meets a1",1,1]'
  assert_eq "$(jq -r 'select(.op == "archive") | .id' "$W/.cel/products/shop/backlog.log.jsonl" | tr '\n' ' ')" "b1 b3 "
  rm -rf "$T"
}

test_backlog_accept_archives_done_items_past_the_age() {
  _bl_fixture
  BL_AGO="10 days"
  _ready_item judged b1
  out="$(_accepted b1 12)"
  assert_contains "$out" "moved 1 item(s) to shop's archive: b1"
  BL_AGO=""
  _ready_item fresh b2
  _accepted b2 13 >/dev/null
  assert_eq "$(_b list --archived --json | jq -c 'map(.id)')" '["b1"]'
  assert_eq "$(_b list --done --json | jq -c 'map(.id)')" '["b2"]'
  rm -rf "$T"
}

test_backlog_archive_setting_is_read_and_checked() {
  _bl_fixture 'backlog: {archive_after_days: 30}'
  BL_AGO="10 days"
  _ready_item judged b1
  _accepted b1 12 >/dev/null
  BL_AGO=""
  _b add --title fresh >/dev/null
  _b drop b2 --why "not now" >/dev/null
  assert_eq "$(_b list --archived --json)" '[]'
  assert_eq "$(_b list --done --json | jq -c 'map(.id)')" '["b1","b2"]'
  rm -rf "$T"
  # A product's own value wins over the workspace's.
  _bl_fixture
  cat > "$W/workspace.yaml" <<'EOS'
name: alpha
backlog: {archive_after_days: 30}
products:
  - name: shop
    repos: [web, api]
    backlog: {archive_after_days: 1}
repos:
  - name: web
    url: git@github.com:someone/web.git
  - name: api
    url: git@github.com:someone/api.git
EOS
  BL_AGO="3 days"
  _ready_item judged b1
  assert_contains "$(_accepted b1 12)" "moved 1 item(s) to shop's archive: b1"
  BL_AGO=""
  rm -rf "$T"
  # A value that is not a day count is refused by the verb; the drop it
  # follows is still recorded, and the auto pass says why it did not run.
  _bl_fixture 'backlog: {archive_after_days: 0}'
  _b add --title one >/dev/null
  out="$(_b drop b1 --why "not now")"
  assert_contains "$out" "b1 dropped"
  assert_contains "$out" "archive_after_days is not a whole number of days from 1 to 3650"
  if out="$(_b archive)"; then echo "archived with a setting that is not a day count"; rm -rf "$T"; return 1; fi
  assert_contains "$out" "archive_after_days is not a whole number of days from 1 to 3650"
  rm -rf "$T"
}

test_backlog_archive_and_restore_belong_to_the_lead_seat() {
  _bl_fixture
  _b add --title one >/dev/null
  _b drop b1 --why "not now" >/dev/null
  local verb out
  for verb in "archive --older-than 0d" "restore b1"; do
    # shellcheck disable=SC2086 # the verb's words
    if out="$(_orch $verb)"; then echo "the builder ran $verb"; rm -rf "$T"; return 1; fi
    assert_contains "$out" "only shop's lead seat (shop-lead, or a person holding product-lead for shop, or an owner) does this - this process is CEL_ROLE=solo"
    # shellcheck disable=SC2086
    if out="$(_as core "" root $verb)"; then echo "core ran $verb"; rm -rf "$T"; return 1; fi
    assert_contains "$out" "core does not edit a product's backlog - ask shop-lead"
  done
  assert_contains "$(_lead archive --older-than 0d)" "moved 1 item(s) to shop's archive: b1"
  assert_contains "$(_lead restore b1)" "b1 restored to shop's backlog: proposed, rank 1"
  rm -rf "$T"
}

test_backlog_an_archive_move_cut_short_is_finished_without_loss() {
  _bl_fixture
  _b add --title one >/dev/null
  _b add --title two >/dev/null
  _b drop b1 --why "not now" >/dev/null
  local f="$W/.cel/products/shop/backlog.yaml"
  cp "$f" "$T/working.before"
  _b archive --older-than 0d >/dev/null
  # The crash: the working file's rename never happened, so b1 is in both files.
  cp "$T/working.before" "$f"
  assert_eq "$(_b list --done --json | jq -c 'map(.id)')" '["b1"]'
  assert_eq "$(_b search one --json | jq -c 'map(.id)')" '["b1"]'
  _b archive --older-than 0d >/dev/null
  assert_eq "$(_b list --done --json | jq length)" 0
  assert_eq "$(_b list --archived --json | jq -c 'map(.id)')" '["b1"]'
  assert_eq "$(_b list --json | jq -c 'map([.id, .rank])')" '[["b2",1]]'
  rm -rf "$T"
}

test_backlog_a_restore_cut_short_is_finished_without_loss() {
  _bl_fixture
  _b add --title one >/dev/null
  _b drop b1 --why "not now" >/dev/null
  _b archive --older-than 0d >/dev/null
  local arch="$W/.cel/products/shop/backlog.archive.yaml"
  cp "$arch" "$T/archive.before"
  _b restore b1 >/dev/null
  # The crash: the archive's rename never happened, so b1 is in both files.
  cp "$T/archive.before" "$arch"
  assert_eq "$(_item b1 | jq -r .status)" proposed
  _b archive --older-than 0d >/dev/null
  assert_eq "$(_b list --json | jq -c 'map(.id)')" '["b1"]'
  assert_eq "$(_b list --archived --json | jq length)" 0
  rm -rf "$T"
}

test_backlog_show_and_search_find_archived_items_by_id_or_words() {
  _bl_fixture
  _ready_item "Sign in with a magic link" b1
  _ready_item "Export the report as CSV" b2
  _b drop b1 --why "replaced" >/dev/null
  _b archive --older-than 0d >/dev/null
  local out
  out="$(_b show b1)"
  assert_contains "$out" "Sign in with a magic link"
  assert_contains "$out" "yes - cel backlog restore b1 brings it back"
  assert_eq "$(_item b1 | jq -c '[.id, .status, .archived]')" '["b1","dropped",true]'
  assert_eq "$(_b search magic --json | jq -c 'map([.id, .archived])')" '[["b1",true]]'
  assert_eq "$(_b search CSV --json | jq -c 'map([.id, .archived])')" '[["b2",null]]'
  assert_eq "$(_b search b1 --json | jq -c 'map(.id)')" '["b1"]'
  assert_eq "$(_b search magic link --json | jq -c 'map(.id)')" '["b1"]'
  assert_eq "$(_b search magic CSV --json | jq -c 'map(.id)')" '[]'
  out="$(_b search magic)"
  assert_contains "$out" "b1"
  assert_contains "$out" "archived"
  if out="$(_b search)"; then echo "a search with no words ran"; rm -rf "$T"; return 1; fi
  assert_contains "$out" "cel backlog search: give the words or an item id to find"
  # An archived item is read, never changed, until it is restored.
  if out="$(_b edit b1 --title renamed)"; then echo "an archived item was edited"; rm -rf "$T"; return 1; fi
  assert_contains "$out" "b1 is archived - cel backlog restore b1 brings it back"
  rm -rf "$T"
}

test_backlog_ids_stay_unique_across_working_and_archive() {
  _bl_fixture
  _b add --title one >/dev/null
  _b add --title two >/dev/null
  _b drop b1 --why x >/dev/null
  _b drop b2 --why y >/dev/null
  _b archive --older-than 0d >/dev/null
  assert_eq "$(_b list --archived --json | jq -c 'map(.id)')" '["b1","b2"]'
  # The working file is lost (a box restored from an older copy of it): the
  # archive still names b1 and b2, so the next id is not one of them.
  rm -f "$W/.cel/products/shop/backlog.yaml"
  assert_contains "$(_b add --title three)" "b3 added"
  assert_eq "$(_b list --archived --json | jq -c 'map(.id)')" '["b1","b2"]'
  rm -rf "$T"
}

test_backlog_restore_brings_an_archived_item_back_as_open() {
  _bl_fixture
  BL_AGO="10 days"
  _ready_item judged b1
  _accepted b1 12 >/dev/null
  BL_AGO=""
  assert_eq "$(_b list --archived --json | jq -c 'map(.id)')" '["b1"]'
  _b add --title second >/dev/null
  assert_contains "$(_b restore b1)" "b1 restored to shop's backlog: ready, rank 2"
  assert_eq "$(_item b1 | jq -c '[.status, .rank, .builder, .archived, .verdict.result, (.prs | length), .verdict.heads["web#12"]]')" "[\"ready\",2,null,null,\"accepted\",1,\"$HA\"]"
  assert_eq "$(_b list --archived --json)" '[]'
  assert_eq "$(tail -1 "$W/.cel/products/shop/backlog.log.jsonl" | jq -r .op)" restore
  if out="$(_b restore b1)"; then echo "restored an item that is not archived"; rm -rf "$T"; return 1; fi
  assert_contains "$out" "no archived item b1 in shop's backlog"
  if out="$(_b restore b9)"; then echo "restored an unknown id"; rm -rf "$T"; return 1; fi
  assert_contains "$out" "no archived item b9 in shop's backlog"
  assert_contains "$(_orch take b1)" "b1 is shop-orch's to build"
  rm -rf "$T"
}

# A real backlog passes one argument's 128 KiB (MAX_ARG_STRLEN): the archive,
# its dry run, search, show and restore read it whole, and a step that fails
# writes nothing.
test_backlog_archive_search_show_and_restore_work_past_one_argument() {
  _bl_fixture
  local why out doc f="$W/.cel/products/shop/backlog.yaml" arch="$W/.cel/products/shop/backlog.archive.yaml" snap
  why="$(head -c 6000 /dev/zero | tr '\0' 'w')"
  # One real open item and one real dropped one, copied into 31 in one write:
  # 57 verbs each rewriting a 200 KB file take minutes.
  _b add --title "item" --why "$why" >/dev/null
  _b add --title "dropped" --why "$why" >/dev/null
  _b drop b2 --why "not now" >/dev/null
  doc="$(yq -c . "$f" | jq -c '
    (.items[] | select(.id == "b1")) as $open | (.items[] | select(.id == "b2")) as $gone
    | .items = ([range(1; 26) as $i | $gone + {id: "b\($i)", title: "item \($i)"}]
               + [range(26; 31) as $i | $open + {id: "b\($i)", title: "item \($i)", rank: ($i - 25)}]
               + [$gone + {id: "b31", title: "the zebra one"}])
    | .next = 32')"
  _backlog_doc_put "$f" shop backlog "$doc" || { rm -rf "$T"; return 1; }
  rm -f "$W/.cel/products/shop/backlog.cache.json"
  [ "$(stat -c %s "$f")" -gt 140000 ] || { echo "the fixture is not past one argument ($(stat -c %s "$f") bytes)"; rm -rf "$T"; return 1; }
  assert_eq "$(_b list --done --json | jq length)" 26 || { rm -rf "$T"; return 1; }
  out="$(_b archive --older-than 0d --dry-run)"
  assert_contains "$out" "would archive 26 item(s) of shop" || { rm -rf "$T"; return 1; }
  [ ! -e "$arch" ] || { echo "a dry run wrote the archive"; rm -rf "$T"; return 1; }
  # A step that fails mid-pass: nothing is written, and it says so.
  snap="$(sha256sum "$f")"
  mkdir -p "$T/badjq"
  printf '#!/bin/bash\ncase "$*" in *"working: .rev"*) exit 1 ;; esac\nexec %q "$@"\n' "$(command -v jq)" > "$T/badjq/jq"; chmod +x "$T/badjq/jq"
  if out="$( (cd "$W" && PATH="$T/badjq:$PATH" cmd_backlog archive --older-than 0d) 2>&1)"; then echo "a failed step archived"; rm -rf "$T"; return 1; fi
  assert_contains "$out" "the archive move could not compare the two files - nothing recorded" || { rm -rf "$T"; return 1; }
  assert_eq "$(sha256sum "$f")" "$snap" || { rm -rf "$T"; return 1; }
  [ ! -e "$arch" ] || { echo "a failed step wrote the archive"; rm -rf "$T"; return 1; }
  assert_contains "$(_b archive --older-than 0d)" "moved 26 item(s) to shop's archive" || { rm -rf "$T"; return 1; }
  assert_eq "$(_b list --json | jq -c 'map(.id)')" '["b26","b27","b28","b29","b30"]' || { rm -rf "$T"; return 1; }
  assert_eq "$(_b list --archived --json | jq length)" 26 || { rm -rf "$T"; return 1; }
  assert_eq "$(_item b3 | jq -c '[.archived, .status, (.why | length)]')" '[true,"dropped",6000]' || { rm -rf "$T"; return 1; }
  assert_eq "$(_b search zebra --json | jq -c 'map([.id, .archived])')" '[["b31",true]]' || { rm -rf "$T"; return 1; }
  assert_contains "$(_b restore b31)" "b31 restored to shop's backlog: proposed, rank 6" || { rm -rf "$T"; return 1; }
  assert_eq "$(_b list --archived --json | jq length)" 25 || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_backlog_backend_without_an_archive_refuses_it_clearly() {
  _bl_fixture 'backlog: { backend: tracker }'
  local BACKLOG_BACKENDS="file tracker"
  _backlog_tracker_list() { printf '[]'; }
  local out
  if out="$(_b archive --older-than 0d)"; then echo "a tracker backend archived"; unset -f _backlog_tracker_list; rm -rf "$T"; return 1; fi
  assert_contains "$out" "the tracker backend keeps no archive - nothing moved"
  if out="$(_b restore b1)"; then echo "a tracker backend restored"; unset -f _backlog_tracker_list; rm -rf "$T"; return 1; fi
  assert_contains "$out" "the tracker backend keeps no archive - nothing moved"
  unset -f _backlog_tracker_list
  rm -rf "$T"
}

test_backlog_readers_read_the_working_file_unless_done_items_are_asked_for() {
  _bl_fixture
  BL_AGO="10 days"
  _ready_item judged b1
  _accepted b1 12 >/dev/null
  BL_AGO=""
  _b add --title open-one >/dev/null
  _b archive --older-than 0d >/dev/null
  assert_eq "$(_b list --json | jq -c 'map(.id)')" '["b2"]'
  assert_eq "$(_b list --all --json | jq -c 'map(.id)')" '["b2"]'
  assert_eq "$(_b list --done --json)" '[]'
  assert_eq "$(_b next --json)" null
  assert_eq "$(_b sync)" "shop: 1 item(s) from the file backend"
  assert_eq "$(jq -c '[.items | map(.id)]' "$W/.cel/products/shop/backlog.cache.json")" '[["b2"]]'
  # Asked for by id, an archived item is found and says where it is.
  assert_eq "$(_item b1 | jq -r .archived)" true
  rm -rf "$T"
}

_bl_say() { printf '%s\n' "$*" >&2; }
# b237: `cel backlog list --all` names each product whose backlog or archive it cannot read, with its file, on stderr in the plain
# form (no colour), still lists the others, and ends 1 - as `cel decide list` and `cel inbox export --all-workspaces` do for one
# unreadable workspace. A read that cannot use the working file shows that product's cache, as a single product's read does.
_bl_all_fixture() { # two products, each with one open item (b1)
  _bl_fixture "$TOOLS"
  _b add --title "shop open" --product shop >/dev/null
  _b add --title "tools open" --product tools >/dev/null
}
_bl_list_all() { # <flags...> -> $out (stdout), $err (stderr), $rc (status)
  rc=0; out="$( (cd "$W" && cmd_backlog list --all "$@") 2>"$T/err")" || rc=$?
  err="$(cat "$T/err")"
}

test_backlog_list_all_names_a_product_whose_backlog_cannot_be_read() {
  _bl_all_fixture
  local f out err rc
  f="$(_F shop)"
  printf 'items: [\n' > "$f"          # broken; the cache still holds shop's item
  _bl_list_all
  assert_eq "$rc" 1 || { _bl_say "plain: status $rc"; return 1; }
  assert_contains "$out" "tools open" || return 1
  assert_contains "$err" "cel backlog list: shop's backlog ($f) cannot be read" || { _bl_say "plain stderr: $err"; return 1; }
  assert_eq "$(grep -c $'\033' "$T/err")" 0 || { _bl_say "stderr is not plain"; return 1; }
  _bl_list_all --json
  assert_eq "$rc" 1 || { _bl_say "json: status $rc"; return 1; }
  assert_eq "$(jq -c '[.[].product] | index("tools") != null' <<<"$out")" true || { _bl_say "json: $out"; return 1; }
  assert_contains "$err" "cel backlog list: shop's backlog ($f) cannot be read" || { _bl_say "json stderr: $err"; return 1; }
  _bl_list_all --archived
  assert_eq "$rc" 1 || { _bl_say "archived: status $rc"; return 1; }
  assert_contains "$err" "cel backlog list: shop's backlog ($f) cannot be read" || { _bl_say "archived stderr: $err"; return 1; }
  rm -rf "$T"
}

test_backlog_list_all_leaves_out_an_unreadable_backlog_with_no_cache_and_names_it() {
  _bl_all_fixture
  local f out err rc
  f="$(_F shop)"
  rm -f "$W/.cel/products/shop/backlog.cache.json"
  printf 'items: [\n' > "$f"
  _bl_list_all --json
  assert_eq "$rc" 1 || { _bl_say "json: status $rc"; return 1; }
  assert_eq "$(jq -c '[.[].product]' <<<"$out")" '["tools"]' || { _bl_say "json: $out"; return 1; }
  assert_contains "$err" "cel backlog list: shop's backlog ($f) cannot be read" || { _bl_say "json stderr: $err"; return 1; }
  _bl_list_all
  assert_eq "$rc" 1 || { _bl_say "plain: status $rc"; return 1; }
  assert_contains "$out" "tools open" || return 1
  case "$out" in *"shop open"*) _bl_say "plain listed the unreadable product's item"; return 1 ;; esac
  assert_contains "$err" "cel backlog list: shop's backlog ($f) cannot be read" || { _bl_say "plain stderr: $err"; return 1; }
  rm -rf "$T"
}

test_backlog_list_all_names_a_product_whose_archive_cannot_be_read() {
  _bl_fixture "$TOOLS"
  _b add --title "shop done" --product shop >/dev/null
  _b add --title "tools done" --product tools >/dev/null
  _b drop b1 --product shop --why "not now" >/dev/null
  _b drop b1 --product tools --why "not now" >/dev/null
  _b archive --older-than 0d --product tools >/dev/null
  _b archive --older-than 0d --product shop >/dev/null
  _b add --title "shop open" --product shop >/dev/null
  _b add --title "tools open" --product tools >/dev/null
  local a out err rc
  a="$W/.cel/products/shop/backlog.archive.yaml"
  printf 'items: [\n' > "$a"
  # the working lists do not read the archive: nothing is named, the status is 0, the open items are listed
  _bl_list_all
  assert_eq "$rc" 0 || { _bl_say "plain: status $rc: $err"; return 1; }
  assert_contains "$out" "shop open" || return 1
  assert_eq "$err" "" || { _bl_say "plain stderr: $err"; return 1; }
  _bl_list_all --json
  assert_eq "$rc" 0 || { _bl_say "json: status $rc: $err"; return 1; }
  assert_eq "$(jq -c '[.[].product] | sort' <<<"$out")" '["shop","tools"]' || { _bl_say "json: $out"; return 1; }
  assert_eq "$err" "" || { _bl_say "json stderr: $err"; return 1; }
  # the archive is read: shop's is named with its file, tools' archived item is listed, the status is 1
  _bl_list_all --archived
  assert_eq "$rc" 1 || { _bl_say "archived: status $rc"; return 1; }
  assert_contains "$out" "tools done" || { _bl_say "archived: $out"; return 1; }
  case "$out" in *"shop done"*) _bl_say "archived listed the unreadable archive's item"; return 1 ;; esac
  assert_contains "$err" "cel backlog list: shop's archive ($a) cannot be read" || { _bl_say "archived stderr: $err"; return 1; }
  assert_eq "$(grep -c $'\033' "$T/err")" 0 || { _bl_say "stderr is not plain"; return 1; }
  _bl_list_all --archived --json
  assert_eq "$rc" 1 || { _bl_say "archived json: status $rc"; return 1; }
  assert_eq "$(jq -c '[.[].product]' <<<"$out")" '["tools"]' || { _bl_say "archived json: $out"; return 1; }
  assert_contains "$err" "cel backlog list: shop's archive ($a) cannot be read" || { _bl_say "archived json stderr: $err"; return 1; }
  rm -rf "$T"
}

test_backlog_list_all_archived_names_the_working_file_when_that_is_what_cannot_be_read() {
  _bl_all_fixture
  _b drop b1 --product tools --why "not now" >/dev/null
  _b archive --older-than 0d --product tools >/dev/null
  local f out err rc
  f="$(_F shop)"
  printf 'items: [\n' > "$f"
  _bl_list_all --archived --json
  assert_eq "$rc" 1 || { _bl_say "status $rc"; return 1; }
  assert_eq "$(jq -c '[.[].product]' <<<"$out")" '["tools"]' || { _bl_say "$out"; return 1; }
  assert_contains "$err" "cel backlog list: shop's backlog ($f) cannot be read" || { _bl_say "stderr: $err"; return 1; }
  rm -rf "$T"
}
