# Buke

Buke reviews staged Git changes against the rules in `AGENTS.md`. Run it directly or install it as a `pre-commit` hook.

## Try it without an AI account

From the root of a clean Buke checkout, paste the following into Bash. You need Bash, Python 3, and a Git version that supports `git hook run`. The example uses a mock provider and a temporary Git repository: it needs no credentials or network access and makes no commits.

```bash
(
  set -eu
  buke="$(pwd -P)/bin/buke"
  test -x "$buke"

  scratch=$(mktemp -d "${TMPDIR:-/tmp}/buke-quickstart.XXXXXXXX")
  trap 'rm -rf -- "$scratch"' EXIT

  # Isolate the demo from the checkout and your personal Git configuration.
  git_env=$(git rev-parse --local-env-vars)
  while IFS= read -r name; do unset "$name"; done <<< "$git_env"
  export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$scratch/gitconfig"
  : > "$GIT_CONFIG_GLOBAL"
  mkdir "$scratch/template" "$scratch/project"
  git init -q --template="$scratch/template" "$scratch/project"
  cd "$scratch/project"

  printf '# Project rules\nReview only staged changes.\n' > AGENTS.md
  printf 'staged example\n' > example.txt
  git add -- example.txt
  printf 'unstaged example\n' > example.txt

  provider="$scratch/mock-provider"
  export REVIEW_INPUT="$scratch/review-input"
  cat > "$provider" <<'MOCK'
#!/bin/sh
cat > "$REVIEW_INPUT" || exit 77
exit "${MOCK_STATUS:-0}"
MOCK
  chmod +x "$provider"

  # Review directly, then inspect exactly what the provider received.
  MOCK_STATUS=0 "$buke" review --provider-exec "$provider"
  grep -Fx -- '+staged example' "$REVIEW_INPUT"
  if grep -Fq -- 'unstaged example' "$REVIEW_INPUT"; then
    printf 'Unexpected unstaged content in provider input.\n' >&2
    exit 1
  fi

  # Run the hook without making a commit. Nonzero outcomes are expected.
  "$buke" install --provider-exec "$provider"
  test -x .git/hooks/pre-commit
  for mock_status in 0 1 77; do
    case "$mock_status" in
      0) expected=0 ;;
      1) expected=1 ;;
      77) expected=3 ;;
    esac
    actual=0
    MOCK_STATUS="$mock_status" git hook run pre-commit || actual=$?
    printf 'Provider exit %s -> hook exit %s\n' "$mock_status" "$actual"
    test "$actual" -eq "$expected"
  done

  # Uninstall using the same provider path used to install the hook.
  "$buke" uninstall --provider-exec "$provider"
  test ! -e .git/hooks/pre-commit
  test ! -L .git/hooks/pre-commit
  printf 'Hook removed.\n'
)
```

| Buke exit code | Meaning | Hook behavior during a commit |
| --- | --- | --- |
| `0` | Review passed. | Lets the commit proceed. |
| `1` | The provider rejected the staged changes. | Blocks the commit. |
| `3` | The provider failed; no verdict was obtained. | Blocks the commit. |

The mock returns `77` to simulate a provider failure; Buke reports that as `3`, not as a rejection. The staged content reaches the mock, but the edit made after `git add` does not. The temporary repository is removed when the example exits.

## Review two local Git refs

Preview a committed comparison without calling a provider:

```bash
buke review --base-ref main --head-ref feature-branch --dry-run
```

Both refs must resolve to local commits. Buke uses `AGENTS.md` from `main` and
shows the diff from the common ancestor to `feature-branch`, ignoring the
checkout's index and working-tree changes. Repository `.gitattributes` are read
from the base commit. Buke does not fetch missing history. To pass the same
input to a provider, replace `--dry-run` with `--provider-exec /absolute/path/to/provider`.

## Reuse approvals locally (opt-in)

Append `--cache --cache-context <id>` to a provider-backed staged or local-ref
review:

```bash
buke review --provider-exec /absolute/path/to/provider --cache --cache-context config-v1
```

Use a non-secret ID of 1–128 ASCII characters. Start with a letter or digit;
the remaining characters can also include `.`, `_`, `:`, or `-`. Change the ID
whenever the model, endpoint, options, or other verdict-affecting settings
change. Buke cannot infer the effective configuration of an arbitrary executable.

Buke caches only approvals for the complete review in the private
`$HOME/.buke-cache` directory, outside the checkout. Entries contain only a key
and an approval marker; they contain no rules, diff, response, or credentials.
If Buke cannot verify that the directory and entry are private, it runs a live
review instead. Dry runs and installed hooks never use the cache.

## Run the tests

From the repository root, with Bash, Python 3, and a Git version that supports `git hook run`:

```bash
bash tests/run.sh
```

The runner reports each of the eight suites, continues after a failure, and
returns the first failure's exit code. The tests use mock providers and loopback
HTTP; they do not need provider credentials.

<!-- Temporary change for the issue approval workflow smoke test. Do not merge. -->
