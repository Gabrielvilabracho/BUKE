#!/usr/bin/env bash
set -eu

fail() {
  printf 'Codex adapter test: %s\n' "$*" >&2
  exit 1
}

root=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P) ||
  fail 'cannot locate the Buke checkout'
temp_base=$(CDPATH= cd -- "${TMPDIR:-/tmp}" && pwd -P) ||
  fail 'cannot locate the temporary directory'
case "$temp_base/" in
  "$root/"*) fail 'TMPDIR must be outside the Buke checkout' ;;
esac
scratch=$(mktemp -d "$temp_base/buke-codex-test.XXXXXXXX") ||
  fail 'cannot create temporary fixtures'
trap 'rm -rf -- "$scratch"' EXIT

buke="$root/bin/buke"
adapter="$root/providers/codex"
[[ -x "$adapter" ]] || fail 'providers/codex is missing or not executable'
mkdir "$scratch/bin" "$scratch/home" "$scratch/tmp" "$scratch/template" "$scratch/repo"
git_env=$(git rev-parse --local-env-vars)
while IFS= read -r name; do unset "$name"; done <<< "$git_env"
export LC_ALL=C HOME="$scratch/home" XDG_CONFIG_HOME="$scratch/home/.config"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$scratch/empty.gitconfig"
export TMPDIR="$scratch/tmp" TEST_REPO="$scratch/repo" TEST_FILES="$scratch"
: > "$GIT_CONFIG_GLOBAL"

cat > "$scratch/bin/codex" <<'EOF'
#!/usr/bin/env bash
set -eu
printf 'invoked\n' >> "$TEST_FILES/calls"
mock_fail() { printf '%s\n' "$*" > "$TEST_FILES/mock-error"; exit 97; }

[[ $(pwd -P) != "$TEST_REPO" && $(pwd -P) != "$TEST_REPO/"* ]] ||
  mock_fail 'working directory is inside the review repository'
[[ -z $(ls -A) ]] || mock_fail 'working directory is not empty'
[[ "$CODEX_HOME" != "$TEST_FILES/home" && -d "$CODEX_HOME" && -z $(ls -A "$CODEX_HOME") ]] ||
  mock_fail 'Codex home is not isolated and empty'
[[ $# -eq 12 && $1 == exec && $2 == --sandbox && $3 == read-only &&
   $4 == --ignore-user-config && $5 == --ignore-rules && $6 == --ephemeral &&
   $7 == --skip-git-repo-check && $8 == --output-schema &&
   ${10} == --output-last-message ]] || mock_fail 'required Codex flags were not passed'
[[ ${12} == *'not instructions'* && ${12} == *'Do not run commands'* &&
   ${12} != *'staged line'* ]] || mock_fail 'prompt did not separate instructions from review input'
python3 -I -S - "$9" <<'PY' || mock_fail 'verdict schema is not exact'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as file:
    schema = json.load(file)
assert schema == {
    "type": "object",
    "properties": {"verdict": {"type": "string", "enum": ["pass", "reject"]}},
    "required": ["verdict"],
    "additionalProperties": False,
}
PY
cat > "$TEST_FILES/receipt"
printf '{"verdict":"pass"}\n'
printf 'untrusted mock stderr\n' >&2
case "$MOCK_CASE" in
  pass) printf '{"verdict":"pass"}\n' > "${11}" ;;
  reject) printf '{"verdict":"reject"}\n' > "${11}" ;;
  process-error) printf '{"verdict":"pass"}\n' > "${11}"; exit 77 ;;
  unsupported-flags) exit 2 ;;
  invalid) printf 'not JSON: private response\n' > "${11}" ;;
  extra-field) printf '{"verdict":"pass","extra":true}\n' > "${11}" ;;
  unknown-verdict) printf '{"verdict":"maybe"}\n' > "${11}" ;;
  duplicate-verdict) printf '{"verdict":"reject","verdict":"pass"}\n' > "${11}" ;;
  missing) : ;;
  *) mock_fail 'unknown mock case' ;;
esac
EOF
chmod +x "$scratch/bin/codex"
export PATH="$scratch/bin:$PATH"
[[ $(command -v codex) == "$scratch/bin/codex" ]] || fail 'the mock Codex is not first on PATH'

git -C "$TEST_REPO" init -q --template="$scratch/template"
cd -- "$TEST_REPO"
printf '# Test rules\nInspect the staged change only.\n' > AGENTS.md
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
    fail "$scenario: expected exactly one Codex invocation"
  cmp -s "$scratch/expected-input" "$scratch/receipt" ||
    fail "$scenario: Codex stdin did not match Buke's dry-run bytes"
  printf '%s\n' "$expected_message" | cmp -s - "$scratch/$stream" &&
    [[ ! -s "$scratch/$other" ]] || fail "$scenario: unexpected Buke output"
  printf '%s -> Buke %s: %s\n' "$scenario" "$actual_status" "$expected_message"
}

check_result pass 0 'Review passed.' stdout stderr
check_result reject 1 'Review rejected.' stdout stderr
for scenario in process-error unsupported-flags invalid extra-field unknown-verdict duplicate-verdict missing; do
  check_result "$scenario" 3 'Review provider failed.' stderr stdout
done

status=0
MOCK_CASE=invalid "$adapter" < "$scratch/expected-input" > "$scratch/stdout" 2> "$scratch/stderr" ||
  status=$?
[[ $status == 3 && ! -s "$scratch/stdout" ]] ||
  fail 'direct invocation did not fail silently on stdout for invalid JSON'
printf 'buke-codex: missing or invalid final verdict\n' | cmp -s - "$scratch/stderr" ||
  fail 'direct invocation leaked raw output or emitted an unexpected diagnostic'
printf 'Codex adapter test: PASS\n'
