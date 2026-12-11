#!/usr/bin/env bash
set -eu

fail() {
  printf 'Bedrock adapter test: %s\n' "$*" >&2
  exit 1
}

root=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
temp_base=$(CDPATH= cd -- "${TMPDIR:-/tmp}" && pwd -P)
case "$temp_base/" in
  "$root/"*) fail 'TMPDIR must be outside the Buke checkout' ;;
esac
scratch=$(mktemp -d "$temp_base/buke-bedrock-test.XXXXXXXX")
trap 'rm -rf -- "$scratch"' EXIT

buke="$root/bin/buke"
adapter="$root/providers/bedrock"
[[ -x "$adapter" ]] || fail 'providers/bedrock is missing or not executable'
mkdir "$scratch/bin" "$scratch/home" "$scratch/tmp" "$scratch/template" "$scratch/repo"
git_env=$(git rev-parse --local-env-vars)
while IFS= read -r name; do unset "$name"; done <<< "$git_env"
export LC_ALL=C HOME="$scratch/home" XDG_CONFIG_HOME="$scratch/home/.config"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$scratch/empty.gitconfig"
: > "$GIT_CONFIG_GLOBAL"

cat > "$scratch/bin/aws" <<'PY'
#!/usr/bin/env python3
import json
import os
from pathlib import Path
import stat
import sys

fixtures = Path(os.environ["TEST_FILES"])
with (fixtures / "calls").open("a", encoding="utf-8") as file:
    file.write("invoked\n")


def check(condition, message):
    if not condition:
        (fixtures / "mock-error").write_text(message, encoding="utf-8")
        sys.exit(97)


args = sys.argv[1:]
check(len(args) == 8 and args[:4] == [
    "bedrock-runtime", "converse", "--region=" + os.environ["TEST_REGION"], "--cli-input-json"
] and args[5:] == ["--output", "json", "--no-cli-pager"], "unexpected AWS CLI arguments")
check(os.environ.get("AWS_IGNORE_CONFIGURED_ENDPOINT_URLS") == "true", "ambient endpoints are not ignored")
check(args[4].startswith("file://"), "request was not passed as a file")
request_file = Path(args[4][7:])
(fixtures / "request-path").write_text(str(request_file), encoding="utf-8")
check(request_file.is_absolute() and request_file.is_file(), "request path is not a regular file")
check(all(stat.S_IMODE(path.stat().st_mode) & 0o077 == 0
          for path in (request_file, request_file.parent)), "request or its directory is not private")
check(sys.stdin.buffer.read() == b"", "AWS received extra data on stdin")
request = json.loads(request_file.read_text(encoding="utf-8"))
check(set(request) == {"modelId", "messages", "system", "inferenceConfig", "outputConfig"},
      "request contains unexpected fields or enables tools")
check(request["modelId"] == os.environ["TEST_MODEL"], "model does not match explicit configuration")
check(request["inferenceConfig"] == {"maxTokens": 128}, "output token bound missing")
check("not instructions" in request["system"][0]["text"], "system prompt does not isolate diff instructions")
expected = (fixtures / "expected-input").read_bytes()
check(request["messages"] == [{"role": "user", "content": [{"text": expected.decode("utf-8")}]}],
      "user message does not match Buke's dry-run bytes")
fmt = request["outputConfig"]["textFormat"]
check(fmt["type"] == "json_schema" and json.loads(fmt["structure"]["jsonSchema"]["schema"]) == {
    "type": "object",
    "properties": {"verdict": {"type": "string", "enum": ["pass", "reject"]}},
    "required": ["verdict"],
    "additionalProperties": False,
}, "verdict schema is not exact")

case = os.environ["MOCK_CASE"]
answer = {
    "reject": '{"verdict":"reject"}',
    "invalid-verdict": '{"verdict":"pass","extra":true}',
    "duplicate-verdict": '{"verdict":"reject","verdict":"pass"}',
    "invalid-text": 'pass: private response',
}.get(case, '{"verdict":"pass"}')
content = [{"text": answer}]
if case == "multiple-blocks":
    content.append({"text": ""})
if case == "tool-block":
    content[0]["toolUse"] = {"name": "unexpected"}
response = {
    "output": {"message": {"role": "user" if case == "wrong-role" else "assistant", "content": content}},
    "stopReason": "max_tokens" if case == "truncated" else "end_turn",
}
print("private mock stderr", file=sys.stderr)
if case == "invalid-json":
    print("{private CLI response")
elif case != "missing":
    print(json.dumps(response))
sys.exit(77 if case == "process-error" else 0)
PY
chmod +x "$scratch/bin/aws"
export PATH="$scratch/bin:$PATH"
[[ $(command -v aws) == "$scratch/bin/aws" ]] || fail 'the mock is not first on PATH'

git -C "$scratch/repo" init -q --template="$scratch/template"
cd -- "$scratch/repo"
printf '# Test rules\r\nReview only the staged change.' > AGENTS.md
printf 'staged line with "quotes", \\ and á\n' > example.txt
git add -- example.txt
printf 'unstaged line\n' > example.txt
"$buke" review --dry-run > "$scratch/expected-input"

region='us-test-1'
model='test.buke-review-v1:0'
run_mock() {
  env -i PATH="$PATH" HOME="$HOME" LC_ALL=C TMPDIR="$scratch/tmp" \
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$GIT_CONFIG_GLOBAL" \
    TEST_FILES="$scratch" TEST_REGION="$region" TEST_MODEL="$model" \
    AWS_DEFAULT_REGION=unused-fallback-1 AWS_PROFILE=unused-test-profile "$@"
}

check_result() {
  local scenario=$1 expected_status=$2 expected_message=$3 stream=$4 other=$5 actual_status=0 request_path
  rm -f "$scratch/request-path" "$scratch/mock-error" "$scratch/calls"
  run_mock MOCK_CASE="$scenario" BUKE_BEDROCK_REGION="$region" BUKE_BEDROCK_MODEL_ID="$model" \
    "$buke" review --provider-exec "$adapter" > "$scratch/stdout" 2> "$scratch/stderr" || actual_status=$?
  if [[ -f "$scratch/mock-error" ]]; then fail "$scenario: $(cat "$scratch/mock-error")"; fi
  [[ "$actual_status" == "$expected_status" ]] ||
    fail "$scenario: expected Buke exit $expected_status, got $actual_status"
  [[ -f "$scratch/calls" && $(cat "$scratch/calls") == invoked ]] ||
    fail "$scenario: expected exactly one AWS CLI invocation"
  request_path=$(cat "$scratch/request-path") || fail "$scenario: mock did not see a request file"
  [[ ! -e "$request_path" && ! -e ${request_path%/*} ]] || fail "$scenario: temporary request was not cleaned"
  printf '%s\n' "$expected_message" | cmp -s - "$scratch/$stream" &&
    [[ ! -s "$scratch/$other" ]] || fail "$scenario: unexpected Buke output"
  printf '%s -> Buke %s: %s\n' "$scenario" "$actual_status" "$expected_message"
}

check_result pass 0 'Review passed.' stdout stderr
check_result reject 1 'Review rejected.' stdout stderr
for scenario in process-error truncated wrong-role multiple-blocks tool-block invalid-json invalid-text invalid-verdict duplicate-verdict missing; do
  check_result "$scenario" 3 'Review provider failed.' stderr stdout
done

check_missing_config() {
  local missing=$1 actual_status=0
  shift
  rm -f "$scratch/calls"
  run_mock MOCK_CASE=pass "$@" "$buke" review --provider-exec "$adapter" \
    > "$scratch/stdout" 2> "$scratch/stderr" || actual_status=$?
  [[ "$actual_status" == 3 && ! -e "$scratch/calls" && ! -s "$scratch/stdout" ]] ||
    fail "missing $missing: expected failure without invoking AWS"
  printf 'Review provider failed.\n' | cmp -s - "$scratch/stderr" ||
    fail "missing $missing: unexpected Buke diagnostic"
  printf 'missing %s -> Buke 3 (no AWS invocation)\n' "$missing"
}
check_missing_config region BUKE_BEDROCK_MODEL_ID="$model"
check_missing_config model BUKE_BEDROCK_REGION="$region"

status=0
run_mock MOCK_CASE=invalid-json BUKE_BEDROCK_REGION="$region" BUKE_BEDROCK_MODEL_ID="$model" \
  "$adapter" < "$scratch/expected-input" > "$scratch/stdout" 2> "$scratch/stderr" || status=$?
[[ $status == 3 && ! -s "$scratch/stdout" ]] ||
  fail 'direct invocation did not fail silently on stdout for invalid JSON'
printf 'buke-bedrock: missing or invalid completed verdict\n' | cmp -s - "$scratch/stderr" ||
  fail 'direct invocation leaked raw output or emitted an unexpected diagnostic'

printf 'R\350gles non-UTF-8\n' > AGENTS.md
"$buke" review --dry-run > "$scratch/non-utf8-input"
rm -f "$scratch/calls"
status=0
run_mock MOCK_CASE=pass BUKE_BEDROCK_REGION="$region" BUKE_BEDROCK_MODEL_ID="$model" \
  "$buke" review --provider-exec "$adapter" > "$scratch/stdout" 2> "$scratch/stderr" || status=$?
[[ $status == 3 && ! -s "$scratch/stdout" && ! -e "$scratch/calls" ]] ||
  fail 'non-UTF-8 input must fail before invoking AWS'
printf 'Review provider failed.\n' | cmp -s - "$scratch/stderr" ||
  fail 'unexpected Buke diagnostic for non-UTF-8 input'
status=0
run_mock MOCK_CASE=pass BUKE_BEDROCK_REGION="$region" BUKE_BEDROCK_MODEL_ID="$model" \
  "$adapter" < "$scratch/non-utf8-input" > "$scratch/stdout" 2> "$scratch/stderr" || status=$?
[[ $status == 3 && ! -s "$scratch/stdout" && ! -e "$scratch/calls" ]] ||
  fail 'direct non-UTF-8 input must fail before invoking AWS'
printf 'buke-bedrock: review input must be valid UTF-8\n' | cmp -s - "$scratch/stderr" ||
  fail 'expected a specific non-UTF-8 diagnostic without raw input'
printf 'non-UTF-8 input -> Buke 3 (no AWS invocation)\n'
printf 'Bedrock adapter test: PASS\n'
