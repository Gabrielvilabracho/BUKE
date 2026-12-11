---
name: testing-coverage
description: "Trigger: Buke tests, mock provider, loopback HTTP, compatibility. Select suites and compare observable behavior."
license: Apache-2.0
metadata:
  author: Gabrielvilabracho
  version: "1.0"
---

# Testing coverage

## Activation Contract

Load before choosing Buke tests, changing a fixture, or verifying compatibility.

## Hard Rules

- Create Git fixtures in temporary directories outside the checkout. Isolate `HOME` and Git configuration; install hooks only in fixture repositories.
- Use mock executables in place of real providers. For HTTP tests, use a fake server bound to `127.0.0.1`. Do not use real credentials or external endpoints.

## Decision Gates

Run `bash tests/run.sh` from Buke's root for the full check, especially when
changing shared CLI or provider-execution behavior. For a focused check, run
the matching suite directly from the same directory:

| Change | Command |
| --- | --- |
| CLI, input rendering, or Git hooks | `bash tests/e2e.sh` |
| Codex adapter | `bash tests/codex-adapter.sh` |
| OpenCode adapter | `bash tests/opencode-adapter.sh` |
| Claude Code adapter | `bash tests/claude-adapter.sh` |
| Amazon Bedrock adapter | `bash tests/bedrock-adapter.sh` |
| OpenAI-compatible HTTP adapter | `bash tests/openai-compatible-adapter.sh` |
| Local-ref review | `bash tests/pr-mode.sh` |
| Opt-in approval cache | `bash tests/cache.sh` |

## Execution Steps

1. When a change could affect an existing contract, run the baseline and candidate against the same fixture inputs and mock outcomes.
2. Capture stdout, stderr, and exit status separately. Compare the streams and the exact bytes received by the mock; for hook changes, compare installed hook bytes too.

## Output Contract

Report each command and exit status, any observed differences, and checks not run.

## References

- [`tests/e2e.sh`](../../tests/e2e.sh) — temporary Git and hook fixtures, mock stdin capture.
- [`tests/openai-compatible-adapter.sh`](../../tests/openai-compatible-adapter.sh) — loopback HTTP fixtures.
