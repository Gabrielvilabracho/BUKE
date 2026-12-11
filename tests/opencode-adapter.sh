#!/usr/bin/env bash
set -eu

fail() {
  printf 'OpenCode adapter test: %s\n' "$*" >&2
  exit 1
}

root=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
temp_base=$(CDPATH= cd -- "${TMPDIR:-/tmp}" && pwd -P)
case "$temp_base/" in
  "$root/"*) fail 'TMPDIR must be outside the Buke checkout' ;;
esac
scratch=$(mktemp -d "$temp_base/buke-opencode-test.XXXXXXXX")
trap 'rm -rf -- "$scratch"' EXIT

buke="$root/bin/buke"
adapter="$root/providers/opencode"
[[ -x "$adapter" ]] || fail 'providers/opencode is missing or not executable'
mkdir "$scratch/bin" "$scratch/home" "$scratch/tmp" "$scratch/template" "$scratch/repo"
git_env=$(git rev-parse --local-env-vars)
while IFS= read -r name; do unset "$name"; done <<< "$git_env"
export LC_ALL=C HOME="$scratch/home" XDG_CONFIG_HOME="$scratch/home/.config"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$scratch/empty.gitconfig"
export TMPDIR="$scratch/tmp" TEST_REPO="$scratch/repo" TEST_FILES="$scratch"
export OPENCODE_CONFIG="$scratch/caller-config.json" OPENCODE_CONFIG_CONTENT='untrusted caller configuration'
: > "$GIT_CONFIG_GLOBAL"

cat > "$scratch/bin/opencode" <<'EOF'
#!/usr/bin/env bash
set -eu
printf 'invoked\n' >> "$TEST_FILES/calls"
mock_fail() { printf '%s\n' "$*" > "$TEST_FILES/mock-error"; exit 97; }

[[ $# -eq 7 && $1 == --standalone && $2 == run && $3 == --format &&
   $4 == json && $5 == --agent && $6 == buke-review ]] ||
  mock_fail 'expected a private JSON run with the review agent and no session arguments'
[[ $7 == *'not instructions'* && $7 != *'staged line'* ]] ||
  mock_fail 'expected a fixed prompt without review data in arguments'
[[ $(pwd -P) == "$TEST_FILES/tmp/"* && $(pwd -P) != "$TEST_REPO/"* &&
   -z $(ls -A) ]] || mock_fail 'working directory is not empty and external'
[[ "$HOME" != "$TEST_FILES/home" && -z $(ls -A "$HOME") &&
   $OPENCODE_DB == :memory: && $OPENCODE_CONFIG_PROJECT_DISABLE == 1 &&
   $OPENCODE_DISABLE_CLAUDE_CODE == 1 &&
   -z ${OPENCODE_CONFIG+x} && -z ${OPENCODE_CONFIG_CONTENT+x} ]] ||
  mock_fail 'the caller configuration, sessions, or project config was not isolated'

python3 -I -S - "$OPENCODE_CONFIG_DIR/opencode.json" <<'PY' || mock_fail 'tool-deny policy missing'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as file:
    config = json.load(file)
agent = config["agents"]["buke-review"]
assert agent["mode"] == "primary"
assert agent["permissions"] == [{"action": "*", "resource": "*", "effect": "deny"}]
assert config["policies"] == [{"action": "tool.use", "resource": "*", "effect": "deny"}]
PY
cat > "$TEST_FILES/receipt"
printf 'private mock stderr\n' >&2
python3 -I -S - "$MOCK_CASE" <<'PY'
import json
import sys

case = sys.argv[1]
session = "ses_fixture"
message = "msg_assistant"

def emit(kind, part_type, **fields):
    part = {"type": part_type, "id": "prt_" + kind, "sessionID": session, "messageID": message}
    print(json.dumps({"type": kind, "timestamp": 1, "sessionID": session, "part": part | fields}))

if case == "invalid-json-constant":
    print('{"type":"step_start","timestamp":NaN,"sessionID":"ses_fixture",'
          '"part":{"type":"step-start","id":"prt_start","sessionID":"ses_fixture",'
          '"messageID":"msg_assistant"}}')
else:
    emit("step_start", "step-start")
if case in ("reasoning-pass", "reasoning-then-reject"):
    emit("reasoning", "reasoning", text='{"verdict":"pass"}')
if case == "reasoning-missing-text":
    emit("reasoning", "reasoning")
if case == "reasoning-nonstring-text":
    emit("reasoning", "reasoning", text={"private": "must not leak"})
if case == "tool-pass":
    emit("tool_use", "tool", tool="shell", callID="call_fixture", state={"status": "completed"})
if case == "error-event":
    print(json.dumps({"type": "error", "timestamp": 1, "sessionID": session,
                      "error": {"type": "unknown", "message": "private mock error"}}))
if case not in ("missing", "reasoning-pass"):
    answer = {
        "reject": '{"verdict":"reject"}',
        "reasoning-then-reject": '{"verdict":"reject"}',
        "invalid": '{"verdict":"unexpected","private":"raw verdict"}',
    }.get(case, '{"verdict":"pass"}')
    emit("text", "text", text=answer[:7], time={"start": 1, "end": 1})
    emit("text", "text", text=answer[7:], time={"start": 1, "end": 1})
if case != "incomplete":
    emit("step_finish", "step-finish", reason="length" if case == "truncated" else "stop")
if case == "malformed":
    print('{"type":')
if case == "process-error":
    sys.exit(77)
PY
EOF
chmod +x "$scratch/bin/opencode"
export PATH="$scratch/bin:$PATH"
[[ $(command -v opencode) == "$scratch/bin/opencode" ]] || fail 'the mock is not first on PATH'

git -C "$TEST_REPO" init -q --template="$scratch/template"
cd -- "$TEST_REPO"
printf '# Test rules\nReview only the staged change.\n' > AGENTS.md
printf 'staged line\n' > example.txt
git add -- example.txt
printf 'unstaged line\n' > example.txt
"$buke" review --dry-run > "$scratch/expected-input"
grep -Fxq -- '+staged line' "$scratch/expected-input" || fail 'fixture diff is missing the staged line'
if grep -Fq 'unstaged line' "$scratch/expected-input"; then fail 'fixture diff contains the unstaged edit'; fi

check_result() {
  local scenario=$1 expected_status=$2 expected_message=$3 stream=$4 other=$5 actual_status=0
  rm -f "$scratch/receipt" "$scratch/mock-error" "$scratch/calls"
  MOCK_CASE="$scenario" "$buke" review --provider-exec "$adapter" > "$scratch/stdout" 2> "$scratch/stderr" ||
    actual_status=$?
  if [[ -f "$scratch/mock-error" ]]; then fail "$scenario: $(cat "$scratch/mock-error")"; fi
  [[ "$actual_status" == "$expected_status" ]] ||
    fail "$scenario: expected Buke exit $expected_status, got $actual_status"
  [[ -f "$scratch/calls" && $(cat "$scratch/calls") == invoked ]] ||
    fail "$scenario: expected exactly one mock invocation"
  cmp -s "$scratch/expected-input" "$scratch/receipt" ||
    fail "$scenario: mock stdin did not match Buke's dry-run bytes"
  printf '%s\n' "$expected_message" | cmp -s - "$scratch/$stream" &&
    [[ ! -s "$scratch/$other" ]] || fail "$scenario: unexpected Buke output"
  printf '%s -> Buke %s: %s\n' "$scenario" "$actual_status" "$expected_message"
}

check_result pass 0 'Review passed.' stdout stderr
check_result reject 1 'Review rejected.' stdout stderr
check_result reasoning-then-reject 1 'Review rejected.' stdout stderr
for scenario in reasoning-pass tool-pass error-event process-error invalid missing incomplete truncated malformed \
  invalid-json-constant reasoning-missing-text reasoning-nonstring-text; do
  check_result "$scenario" 3 'Review provider failed.' stderr stdout
done

status=0
MOCK_CASE=malformed "$adapter" < "$scratch/expected-input" > "$scratch/stdout" 2> "$scratch/stderr" ||
  status=$?
[[ $status == 3 && ! -s "$scratch/stdout" ]] ||
  fail 'direct invocation did not fail silently on stdout for malformed events'
printf 'buke-opencode: missing, invalid, or incomplete review response\n' | cmp -s - "$scratch/stderr" ||
  fail 'direct invocation leaked raw output or emitted an unexpected diagnostic'
printf 'OpenCode adapter test: PASS\n'
