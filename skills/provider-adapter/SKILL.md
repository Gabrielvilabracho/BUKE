---
name: provider-adapter
description: "Trigger: Buke adapter, provider executable, --provider-exec, verdict. Preserve the adapter contract and pair changes with mock tests."
license: Apache-2.0
metadata:
  author: Gabrielvilabracho
  version: "1.0"
---

# Provider adapter

## Activation Contract

Load before adding or changing an executable in `providers/` or changing how Buke invokes it.

## Hard Rules

- Keep each adapter an independent executable in [`providers/`](../../providers/). Use its absolute path with `buke review --provider-exec <absolute-path>`.
- Read review input from stdin: the project rules followed by the staged Git diff. Do not fetch unstaged content to supplement it.
- Never expose credentials, raw review input, or raw provider responses in diagnostics. Buke suppresses adapter stdout and stderr, but direct callers may see them.

## Decision Gates

The adapter's exit status is its verdict. Buke reports its own message and status:

| Adapter result | Buke output | Buke exit |
| --- | --- | ---: |
| `0` (approval) | `Review passed.` on stdout | `0` |
| `1` (rejection) | `Review rejected.` on stdout | `1` |
| Any other status or execution failure | `Review provider failed.` on stderr | `3` |

These are provider-result mappings, not usage or input-preparation errors.

## Execution Steps

1. Change the adapter and its corresponding mock integration test together.
2. Verify exact stdin bytes, the three verdict paths, and sanitized failures. Use [Testing coverage](../testing-coverage/SKILL.md) to select the suite.

## Output Contract

Report the adapter/test pair, the observed CLI results, and any unverified behavior.

## References

- [`bin/buke`](../../bin/buke) — provider path validation, input rendering, execution, and status mapping.
