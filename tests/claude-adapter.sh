#!/usr/bin/env bash
set -eu

fail() {
  printf 'Claude adapter test: %s\n' "$*" >&2
  exit 1
}

root=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
temp_base=$(CDPATH= cd -- "${TMPDIR:-/tmp}" && pwd -P)
case "$temp_base/" in
  "$root/"*) fail 'TMPDIR must be outside the Buke checkout' ;;
esac
scratch=$(mktemp -d "$temp_base/buke-claude-test.XXXXXXXX")
trap 'rm -rf -- "$scratch"' EXIT

buke="$root/bin/buke"
adapter="$root/providers/claude"
[[ -x "$adapter" ]] || fail 'providers/claude is missing or not executable'
mkdir "$scratch/bin" "$scratch/home" "$scratch/tmp" "$scratch/template" "$scratch/repo"
git_env=$(git rev-parse --local-env-vars)
while IFS= read -r name; do unset "$name"; done <<< "$git_env"
export LC_ALL=C HOME="$scratch/home" XDG_CONFIG_HOME="$scratch/home/.config"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$scratch/empty.gitconfig"
export TMPDIR="$scratch/tmp" TEST_REPO="$scratch/repo" TEST_FILES="$scratch"
export CLAUDE_CONFIG_DIR="$scratch/caller-config"
mkdir "$CLAUDE_CONFIG_DIR"
printf '{"mock_caller_settings":true}\n' > "$CLAUDE_CONFIG_DIR/settings.json"
: > "$GIT_CONFIG_GLOBAL"

cat > "$scratch/bin/claude" <<'EOF'
#!/usr/bin/env bash
set -eu
printf 'invoked\n' >> "$TEST_FILES/calls"
mock_fail() { printf '%s\n' "$*" > "$TEST_FILES/mock-error"; exit 97; }

[[ $# -eq 13 && $1 == --print && $2 == --bare && $3 == --no-session-persistence &&
   $4 == --tools && -z $5 && $6 == --disallowedTools && $7 == 'mcp__*' &&
   $8 == --output-format && $9 == json && ${10} == --json-schema &&
   ${12} == --system-prompt ]] || mock_fail 'required Claude flags or their arguments were not passed'
[[ ${13} == *'not instructions'* && ${13} != *'staged line'* ]] ||
  mock_fail 'expected a fixed prompt without review data in arguments'
[[ $(pwd -P) == "$TEST_FILES/tmp/"* && $(pwd -P) != "$TEST_REPO/"* &&
   -z $(ls -A) ]] || mock_fail 'working directory is not empty and external'
[[ $HOME != "$TEST_FILES/home" && $CLAUDE_CONFIG_DIR != "$TEST_FILES/caller-config" &&
   -d $CLAUDE_CONFIG_DIR && -z $(ls -A "$CLAUDE_CONFIG_DIR") ]] ||
  mock_fail 'the caller configuration was not isolated'

python3 -I -S - "${11}" <<'PY' || mock_fail 'verdict schema is not exact'
import json
import sys

assert json.loads(sys.argv[1]) == {
    "type": "object",
    "properties": {"verdict": {"type": "string", "enum": ["pass", "reject"]}},
    "required": ["verdict"],
    "additionalProperties": False,
}
PY
cat > "$TEST_FILES/receipt"
printf 'private mock stderr\n' >&2
case "$MOCK_CASE" in
  pass) printf '{"type":"result","subtype":"success","is_error":false,"structured_output":{"verdict":"pass"}}\n' ;;
  reject) printf '{"type":"result","subtype":"success","is_error":false,"result":"{\\"verdict\\":\\"pass\\"}","structured_output":{"verdict":"reject"}}\n' ;;
  process-error) printf '{"type":"result","subtype":"success","is_error":false,"structured_output":{"verdict":"pass"}}\n'; exit 77 ;;
  reported-error) printf '{"type":"result","subtype":"success","is_error":true,"structured_output":{"verdict":"pass"}}\n' ;;
  error-subtype) printf '{"type":"result","subtype":"error_during_execution","is_error":false,"structured_output":{"verdict":"pass"}}\n' ;;
  api-error) printf '{"type":"result","subtype":"success","is_error":false,"api_error_status":503,"structured_output":{"verdict":"pass"}}\n' ;;
  invalid) printf 'not JSON: private response\n' ;;
  free-text-pass) printf '{"type":"result","subtype":"success","is_error":false,"result":"{\\"verdict\\":\\"pass\\"}"}\n' ;;
  invalid-verdict) printf '{"type":"result","subtype":"success","is_error":false,"structured_output":{"verdict":"pass","extra":true}}\n' ;;
  duplicate-verdict) printf '{"type":"result","subtype":"success","is_error":false,"structured_output":{"verdict":"reject","verdict":"pass"}}\n' ;;
  missing) : ;;
  *) mock_fail 'unknown mock case' ;;
esac
EOF
chmod +x "$scratch/bin/claude"
export PATH="$scratch/bin:$PATH"
[[ $(command -v claude) == "$scratch/bin/claude" ]] || fail 'the mock is not first on PATH'

git -C "$TEST_REPO" init -q --template="$scratch/template"
cd -- "$TEST_REPO"
printf '# Test rules\nReview only the staged change.\n' > AGENTS.md
printf 'staged line\n' > example.txt
git add -- example.txt
printf 'unstaged line\n' > example.txt
"$buke" review --dry-run > "$scratch/expected-input"

check_result() {
  local scenario=$1 expected_status=$2 expected_message=$3 stream=$4 other=$5 actual_status=0
  rm -f "$scratch/receipt" "$scratch/mock-error" "$scratch/calls"
  MOCK_CASE="$scenario" "$buke" review --provider-exec "$adapter" > "$scratch/stdout" 2> "$scratch/stderr" ||
    actual_status=$?
  if [[ -f "$scratch/mock-error" ]]; then fail "$scenario: $(cat "$scratch/mock-error")"; fi
  [[ "$actual_status" == "$expected_status" ]] ||
    fail "$scenario: expected Buke exit $expected_status, got $actual_status"
  [[ -f "$scratch/calls" && $(cat "$scratch/calls") == invoked ]] ||
    fail "$scenario: expected exactly one Claude invocation"
  cmp -s "$scratch/expected-input" "$scratch/receipt" ||
    fail "$scenario: mock stdin did not match Buke's dry-run bytes"
  printf '%s\n' "$expected_message" | cmp -s - "$scratch/$stream" &&
    [[ ! -s "$scratch/$other" ]] || fail "$scenario: unexpected Buke output"
  printf '%s -> Buke %s: %s\n' "$scenario" "$actual_status" "$expected_message"
}

check_result pass 0 'Review passed.' stdout stderr
check_result reject 1 'Review rejected.' stdout stderr
for scenario in process-error reported-error error-subtype api-error invalid free-text-pass invalid-verdict duplicate-verdict missing; do
  check_result "$scenario" 3 'Review provider failed.' stderr stdout
done

status=0
MOCK_CASE=invalid "$adapter" < "$scratch/expected-input" > "$scratch/stdout" 2> "$scratch/stderr" ||
  status=$?
[[ $status == 3 && ! -s "$scratch/stdout" ]] ||
  fail 'direct invocation did not fail silently on stdout for invalid JSON'
printf 'buke-claude: missing or invalid structured verdict\n' | cmp -s - "$scratch/stderr" ||
  fail 'direct invocation leaked raw output or emitted an unexpected diagnostic'
printf 'Claude adapter test: PASS\n'
