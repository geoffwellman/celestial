# shellcheck shell=bash
# What a failed command said (b234): the line a page shows, and the whole of it in the dashboard's log.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/dash-boot.sh"

_err_line() { # stdin: what a command wrote -> the line the page shows
  node --input-type=module -e "
    import { errorLine } from '$CEL_ROOT/tools/dash/childerr.mjs';
    let t = ''; for await (const c of process.stdin) t += c;
    process.stdout.write(errorLine(t));"
}

test_error_line_names_the_error_of_a_real_node_crash() {
  local d; d="$(mktemp -d)"
  printf 'const pools = undefined;\nconsole.log(pools.map((p) => p));\n' > "$d/crash.mjs"
  local said; said="$(node "$d/crash.mjs" 2>&1 || true)"
  assert_contains "$(tail -1 <<<"$said")" "Node.js v" # what the page used to show
  assert_eq "$(_err_line <<<"$said")" "TypeError: Cannot read properties of undefined (reading 'map')"
  said="$(node -e 'JSON.parse("")' 2>&1 || true)"
  assert_eq "$(_err_line <<<"$said")" "SyntaxError: Unexpected end of JSON input"
  said="$(node -e 'require("fs").readFileSync("/no/such/file")' 2>&1 || true)"
  assert_eq "$(_err_line <<<"$said")" "Error: ENOENT: no such file or directory, open '/no/such/file'"
}

test_error_line_of_a_refusal_a_bash_error_and_nothing() {
  assert_eq "$(printf 'warning: a note\n\033[31m✗\033[0m cel skills add: the name is taken\n\n' | _err_line)" "cel skills add: the name is taken"
  assert_eq "$(/bin/bash -c 'no_such_command_here' 2>&1 | _err_line | sed 's/^.*no_such/no_such/')" "no_such_command_here: command not found"
  assert_eq "$(printf '' | _err_line)" ""
  assert_eq "$(printf '\n  \n' | _err_line)" ""
  # a line that only mentions an error is not a crash: the last line stands
  assert_eq "$(printf 'TypeError: quoted in a note\ncel backlog drop: b9 is not yours\n' | _err_line)" "cel backlog drop: b9 is not yours"
  # a refusal after a printed stack is the answer, not the error it went on from
  assert_eq "$(printf 'Error: cache unreadable, going on\n    at read (/x/y.mjs:1:2)\n✗ cel backlog drop: b9 is not yours\n' | _err_line)" "cel backlog drop: b9 is not yours"
  # a secret in the line itself does not reach the page
  assert_eq "$(printf 'cel gateway pools: refused with api_key=aaaabbbb11112222\n' | _err_line)" "cel gateway pools: refused with api_key=[redacted]"
  assert_eq "$(printf 'fatal: unable to access https://%s@forge.example/x.git\n' 'bot:aaaabbbb' | _err_line)" "fatal: unable to access https://[redacted]@forge.example/x.git"
  assert_eq "$(printf 'fatal: unable to access https://aaaabbbbccccdddd1111@forge.example/x.git\n' | _err_line)" "fatal: unable to access https://[redacted]@forge.example/x.git"
  assert_eq "$(printf 'refused: x-api-key: aaaabbbb\n' | _err_line)" "refused: x-api-key: [redacted]"
  assert_eq "$(printf 'refused: Authorization: Basic aaaabbbb\n' | _err_line)" "refused: Authorization: Basic [redacted]"
  # an address with nothing secret in it is left readable
  assert_eq "$(printf 'cannot reach ssh://git@forge.example/x.git or http://127.0.0.1:7770/a@b\n' | _err_line)" "cannot reach ssh://git@forge.example/x.git or http://127.0.0.1:7770/a@b"
}

test_a_failed_command_is_logged_whole_once_with_its_name_and_no_secret() {
  local d out; d="$(mktemp -d)"
  cat > "$d/cel" <<'EOF'
#!/usr/bin/env bash
echo "first line of the trouble" >&2
echo "Authorization: Bearer aaaaaaaabbbbbbbb11112222" >&2
echo "GATEWAY_TOKEN=fake-key-0123456789" >&2
head -c 9000 /dev/zero | tr '\0' x >&2; echo >&2
echo "cel gateway pools: the last line" >&2
exit 7
EOF
  chmod +x "$d/cel"
  out="$(node --input-type=module -e "
    import { execFile } from '$CEL_ROOT/tools/dash/childerr.mjs';
    const go = (args, opts = { timeout: 5000 }) => new Promise((r) => execFile('$d/cel', args, opts, (err) => r(err?.code)));
    const code = await go(['gateway', 'pools', '--json', 'a value nobody should read']);
    await go(['gateway', 'pools', '--json', 'a value nobody should read']);
    process.stdout.write(String(code));" 2> "$d/log")"
  assert_eq "$out" 7
  assert_eq "$(wc -l < "$d/log")" 1 # one line for the two, however many lines it wrote
  assert_contains "$(<"$d/log")" "failed: cel gateway pools: exit 7: first line of the trouble\\nAuthorization: Bearer [redacted]"
  if grep -qE 'fake-key|aaaaaaaabbbbbbbb|nobody should read' "$d/log"; then echo "the log holds a secret or a value: $(cut -c1-300 "$d/log")"; return 1; fi
  [ "$(wc -c < "$d/log")" -lt 4300 ] || { echo "the log line is $(wc -c < "$d/log") bytes"; return 1; }
}

# a request id, a hash or a temporary path that changes each time does not make a new failure of an old one
test_a_failure_whose_id_changes_each_time_is_logged_once() {
  local d; d="$(mktemp -d)"
  printf '#!/usr/bin/env bash\necho "HTTP 502 (request id $1, trace $2, file /tmp/tmp.$3)" >&2\nexit 1\n' > "$d/cel"; chmod +x "$d/cel"
  node --input-type=module -e "
    import { execFile } from '$CEL_ROOT/tools/dash/childerr.mjs';
    const go = (...args) => new Promise((r) => execFile('$d/cel', args, { timeout: 5000 }, r));
    await go('17', '3fa9c01b7e', 'AbCdEf'); await go('18', 'be00d1fa22', 'GhIjKl');" 2> "$d/log"
  assert_eq "$(wc -l < "$d/log")" 1
  assert_contains "$(<"$d/log")" "request id 17"
}

test_an_answer_of_no_is_not_logged_as_a_failure() {
  local d; d="$(mktemp -d)"
  printf '#!/usr/bin/env bash\necho "[]"\nexit 1\n' > "$d/cel"; chmod +x "$d/cel"
  node --input-type=module -e "
    import { execFile } from '$CEL_ROOT/tools/dash/childerr.mjs';
    await new Promise((r) => execFile('$d/cel', ['pipeline', 'validate'], { timeout: 5000 }, r));" 2> "$d/log"
  assert_eq "$(<"$d/log")" ""
}

# the runners all go through the one module: a new one that does not would lose its errors again
test_every_dashboard_runner_uses_the_logged_one() {
  local found; found="$(cd "$CEL_ROOT/tools/dash" && grep -lE "import \{[^}]*\bexecFile\b[^}]*\} from 'node:child_process'" ./*.mjs | grep -v '^./childerr.mjs$' || true)"
  assert_eq "$found" ""
}

# The crash that started b234: the Accounts page starts two of the tests' stand-ins at once, and one read the state file
# the other was still writing. Its write takes 0.6 s here, a moment on a loaded CI runner.
test_accounts_standins_started_together_never_read_half_a_file() {
  local d; d="$(mktemp -d)"
  cat > "$d/slow.mjs" <<'EOF'
import fs, { } from 'node:fs';
import { syncBuiltinESMExports } from 'node:module';
fs.writeFileSync = (path, text) => {
  const fd = fs.openSync(path, 'w');
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 600);
  fs.writeSync(fd, text); fs.closeSync(fd);
};
syncBuiltinESMExports();
EOF
  _standin() { ACCOUNTS_STATE="$d/state.json" node --import "$d/slow.mjs" "$CEL_ROOT/tests/lib/accounts-cel-standin.mjs" "$@"; }
  _standin gateway pools --json > "$d/one" 2> "$d/err.one" &
  local i; for i in {1..100}; do compgen -G "$d/state.json*" > /dev/null && break; sleep 0.02; done
  _standin quota --json > "$d/two" 2> "$d/err.two" || true
  wait
  assert_eq "$(_err_line < "$d/err.one")$(_err_line < "$d/err.two")" ""
  jq -e '.pools | length > 0' "$d/one" > /dev/null && jq -e '.pools | length > 0' "$d/two" > /dev/null
}
