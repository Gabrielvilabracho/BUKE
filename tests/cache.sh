#!/usr/bin/env bash
set -euo pipefail

fail() { printf 'Buke cache test: %s\n' "$*" >&2; exit 1; }
root=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
temp_base=$(CDPATH= cd -- "${TMPDIR:-/tmp}" && pwd -P)
[[ $temp_base != "$root" && $temp_base != "$root/"* ]] ||
  fail 'TMPDIR must be outside the Buke checkout'
scratch=$(mktemp -d "$temp_base/buke-cache-test.XXXXXXXX")
trap 'rm -rf -- "$scratch"' EXIT

git_env=$(git rev-parse --local-env-vars)
while IFS= read -r name; do unset "$name"; done <<< "$git_env"
export LC_ALL=C HOME="$scratch/home" TMPDIR="$scratch/tmp"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=
export GIT_AUTHOR_NAME='Fixture Author' GIT_AUTHOR_EMAIL='fixture@example.invalid'
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
export CALLS="$scratch/calls" MOCK_STATUS=0
mkdir -m 700 "$HOME" "$TMPDIR" "$scratch/template" "$scratch/repo"
: > "$CALLS"
cache_dir="$HOME/.buke-cache"
buke="$root/bin/buke"
provider="$scratch/mock provider"
cat > "$provider" <<'MOCK'
#!/bin/sh
printf 'called\n' >> "$CALLS" || exit 99
cat > /dev/null || exit 99
exit "$MOCK_STATUS"
MOCK
chmod +x "$provider"

git -C "$scratch/repo" init -q --template="$scratch/template"
cd "$scratch/repo"
printf 'base rules\n' > AGENTS.md
git add AGENTS.md
base=$(git commit-tree "$(git write-tree)" -m base)
git update-ref HEAD "$base"
printf 'staged diff\n' > example.txt
git add example.txt
git update-ref refs/heads/topic "$(git commit-tree "$(git write-tree)" -p "$base" -m head)"
cp -R "$scratch/repo" "$scratch/other-repo"

staged=(review --provider-exec "$provider")
refs=(review --base-ref "$base" --head-ref topic --provider-exec "$provider")
call() {
  local expected_status=$1 expected_calls=$2 before after status=0
  shift 2
  before=$(wc -l < "$CALLS")
  "$@" > "$scratch/stdout" 2> "$scratch/stderr" || status=$?
  after=$(wc -l < "$CALLS")
  [[ $status == "$expected_status" ]] || fail "expected exit $expected_status, got $status: $(< "$scratch/stderr")"
  [[ $((after - before)) == "$expected_calls" ]] || fail "expected $expected_calls mock calls, got $((after - before))"
}

check_pass() {
  local expected_calls=$1
  shift
  call 0 "$expected_calls" "$@"
  [[ ! -s "$scratch/stderr" ]] &&
    printf 'Review passed.\n' | cmp -s - "$scratch/stdout" ||
    fail 'unexpected approval output'
}

check_pass 1 "$buke" "${staged[@]}"
check_pass 1 "$buke" "${staged[@]}"
[[ ! -e "$cache_dir" ]] || fail 'review without opt-in touched cache storage'
check_pass 1 "$buke" "${staged[@]}" --cache --cache-context config-a
check_pass 0 "$buke" "${staged[@]}" --cache --cache-context config-a

entries=("$cache_dir"/*)
[[ ${#entries[@]} == 1 && -f ${entries[0]} ]] || fail 'expected one approval entry'
entry=${entries[0]}
key=${entry##*/}
[[ $key =~ ^[a-f0-9]{64}$ ]] || fail 'entry filename is not a cache key'
printf '%s approved\n' "$key" | cmp -s - "$entry" || fail 'entry stores more than key and approval'

# A corrupt, incomplete, or stale entry must miss and report the live result.
export MOCK_STATUS=1
printf '%s approve' "$key" > "$entry"
call 1 1 "$buke" "${staged[@]}" --cache --cache-context config-a
printf '%064d approved\n' 0 > "$entry"
call 1 1 "$buke" "${staged[@]}" --cache --cache-context config-a
printf '%s approved\n' "$key" > "$entry"
chmod 500 "$cache_dir"
call 1 1 "$buke" "${staged[@]}" --cache --cache-context config-a
chmod 700 "$cache_dir"
export MOCK_STATUS=0

# These are byte-identical inputs, but Git review modes and repos are distinct.
call 0 0 "$buke" review --dry-run
cp "$scratch/stdout" "$scratch/staged-preview"
call 0 0 "$buke" review --base-ref "$base" --head-ref topic --dry-run
cmp -s "$scratch/staged-preview" "$scratch/stdout" || fail 'fixture previews differ'
check_pass 1 "$buke" "${refs[@]}" --cache --cache-context config-a
check_pass 0 "$buke" "${refs[@]}" --cache --cache-context config-a
(cd "$scratch/other-repo"; check_pass 1 "$buke" "${staged[@]}" --cache --cache-context config-a)
check_pass 1 "$buke" "${staged[@]}" --cache --cache-context config-b

# Hook invocations must use the live provider even after a manual cached pass.
call 0 0 "$buke" install --provider-exec "$provider"
[[ ! $(< .git/hooks/pre-commit) == *--cache* ]] || fail 'hook gained cache flags'
check_pass 1 .git/hooks/pre-commit
call 0 0 "$buke" uninstall --provider-exec "$provider"

printf 'different rules\n' > AGENTS.md
check_pass 1 "$buke" "${staged[@]}" --cache --cache-context config-a
printf 'different staged diff\n' > example.txt
git add example.txt
check_pass 1 "$buke" "${staged[@]}" --cache --cache-context config-a
printf '# changed provider bytes\n' >> "$provider"
check_pass 1 "$buke" "${staged[@]}" --cache --cache-context config-a
other_provider="$scratch/another provider"
cp -p "$provider" "$other_provider"
check_pass 1 "$buke" review --provider-exec "$other_provider" --cache --cache-context config-a

export MOCK_STATUS=1
call 1 1 "$buke" "${staged[@]}" --cache --cache-context rejects
call 1 1 "$buke" "${staged[@]}" --cache --cache-context rejects
export MOCK_STATUS=77
call 3 1 "$buke" "${staged[@]}" --cache --cache-context failures
call 3 1 "$buke" "${staged[@]}" --cache --cache-context failures

call 2 0 "$buke" "${staged[@]}" --cache
call 2 0 "$buke" "${refs[@]}" --cache --cache-context ''
call 2 0 "$buke" "${staged[@]}" --cache --cache-context 'invalid context'
call 2 0 "$buke" "${staged[@]}" --cache-context config-a
call 2 0 "$buke" review --dry-run --cache --cache-context config-a
call 2 0 "$buke" review --base-ref "$base" --head-ref topic --dry-run --cache --cache-context config-a
call 2 0 "$buke" install --provider-exec "$provider" --cache --cache-context config-a
call 2 0 "$buke" uninstall --provider-exec "$provider" --cache --cache-context config-a
[[ ! -e .git/hooks/pre-commit ]] || fail 'invalid cache options installed a hook'

if [[ $(uname -s) == Darwin ]]; then
  export HOME="$scratch/acl-home" MOCK_STATUS=0
  mkdir -m 700 "$HOME"
  cache_dir="$HOME/.buke-cache"
  acl_args=("$buke" "${staged[@]}" --cache --cache-context acl-safety)
  check_pass 1 "${acl_args[@]}"
  entries=("$cache_dir"/*)
  [[ ${#entries[@]} == 1 && -f ${entries[0]} ]] || fail 'missing ACL probe approval'
  acl_entry=${entries[0]}
  export MOCK_STATUS=1
  for target in "$acl_entry" "$cache_dir"; do
    if [[ $target == "$acl_entry" ]]; then
      grant='everyone allow write'
    else
      grant='everyone allow add_file,delete_child'
    fi
    chmod +a "$grant" "$target"
    call 1 1 "${acl_args[@]}"
    printf 'Review rejected.\n' | cmp -s - "$scratch/stdout" ||
      fail 'ACL fallback did not preserve rejection output'
    [[ ! -s "$scratch/stderr" ]] || fail 'ACL fallback emitted stderr'
    chmod -N "$target"
  done
fi

printf 'Buke cache test: PASS\n'
