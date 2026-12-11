#!/usr/bin/env bash
set -u

suites=(
  tests/e2e.sh
  tests/codex-adapter.sh
  tests/opencode-adapter.sh
  tests/claude-adapter.sh
  tests/bedrock-adapter.sh
  tests/openai-compatible-adapter.sh
  tests/pr-mode.sh
  tests/cache.sh
)

result=0
for suite in "${suites[@]}"; do
  printf '\n==> Running %s\n' "$suite"
  if bash "$suite"; then
    printf '<== PASS %s\n' "$suite"
  else
    status=$?
    printf '<== FAIL %s (exit %s)\n' "$suite" "$status" >&2
    if [ "$result" -eq 0 ]; then
      result=$status
    fi
  fi
done

exit "$result"
