#!/usr/bin/env bash
set -euo pipefail

fail() { printf 'Buke local ref test: %s\n' "$*" >&2; exit 1; }

root=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
temp_base=$(CDPATH= cd -- "${TMPDIR:-/tmp}" && pwd -P)
[[ $temp_base != "$root" && $temp_base != "$root/"* ]] ||
  fail 'TMPDIR must be outside the Buke checkout'
scratch=$(mktemp -d "$temp_base/buke-pr-test.XXXXXXXX")
trap 'rm -rf -- "$scratch"' EXIT

git_env=$(git rev-parse --local-env-vars)
while IFS= read -r name; do unset "$name"; done <<< "$git_env"
export LC_ALL=C HOME="$scratch/home" XDG_CONFIG_HOME="$scratch/home/.config"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=
export GIT_AUTHOR_NAME='Fixture Author' GIT_AUTHOR_EMAIL='fixture@example.invalid'
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
export TMPDIR="$scratch/tmp" RECEIPT="$scratch/provider-stdin" MOCK_STATUS=0
mkdir -p "$HOME" "$TMPDIR" "$scratch/template" "$scratch/repo"
git -C "$scratch/repo" init -q --template="$scratch/template"
cd "$scratch/repo"
buke="$root/bin/buke"
provider="$scratch/mock provider"
cat > "$provider" <<'MOCK'
#!/bin/sh
cat > "$RECEIPT" || exit 99
printf 'mock stdout\n'
printf 'mock stderr\n' >&2
exit "$MOCK_STATUS"
MOCK
chmod +x "$provider"

printf 'ancestor rules\n' > AGENTS.md
git add AGENTS.md
ancestor=$(git commit-tree "$(git write-tree)" -m ancestor)
printf 'base rules without a final newline' > AGENTS.md
printf 'base only\n' > base.txt
git add AGENTS.md base.txt
git update-ref refs/heads/base "$(git commit-tree "$(git write-tree)" -p "$ancestor" -m base)"
git rm -q -f base.txt
printf 'head rules\n' > AGENTS.md
printf 'head committed change\n' > head.txt
git add AGENTS.md head.txt
git update-ref refs/heads/topic "$(git commit-tree "$(git write-tree)" -p "$ancestor" -m head)"
git update-ref refs/heads/unrelated "$(git commit-tree "$(git write-tree)" -m unrelated)"
git rm -q -f AGENTS.md
git update-ref refs/heads/no-rules "$(git commit-tree "$(git write-tree)" -p "$ancestor" -m no-rules)"
git checkout -q --detach topic

printf 'staged only\n' > staged.txt
git add staged.txt
printf 'working directory rules\n' > AGENTS.md
printf 'unstaged only\n' > head.txt
mkdir nested
cd nested

run_buke() {
  result=0
  rm -f -- "$RECEIPT"
  "$buke" "$@" > "$scratch/stdout" 2> "$scratch/stderr" || result=$?
}

pr=(review --base-ref base --head-ref topic)
run_buke "${pr[@]}" --dry-run
[[ $result == 0 ]] || fail "local ref dry-run exited $result: $(< "$scratch/stderr")"
[[ ! -e "$RECEIPT" && ! -s "$scratch/stderr" ]] || fail 'dry-run invoked provider or wrote stderr'
{
  printf '=== Project rules ===\nbase rules without a final newline\n=== Staged diff ===\n'
  git diff --no-ext-diff --no-textconv --no-color --no-relative "$ancestor" topic --
} > "$scratch/expected"
cmp -s "$scratch/expected" "$scratch/stdout" || fail 'dry-run differs from base rules and ancestor-to-head diff'
grep -Fq '+head committed change' "$scratch/stdout" || fail 'dry-run omitted committed head change'
if grep -Eq 'base only|staged only|unstaged only|working directory rules' "$scratch/stdout"; then
  fail 'dry-run included data outside the committed head diff and base rules'
fi
cp "$scratch/stdout" "$scratch/expected"

check_result() {
  local mock=$1 expected_status=$2 expected_message=$3
  shift 3
  export MOCK_STATUS=$mock
  run_buke "$@"
  [[ $result == "$expected_status" ]] || fail "mock $mock returned $result, expected $expected_status"
  cmp -s "$scratch/expected" "$RECEIPT" || fail "mock $mock received unexpected input"
  if [[ $expected_status == 3 ]]; then
    [[ ! -s "$scratch/stdout" ]] &&
      printf '%s\n' "$expected_message" | cmp -s - "$scratch/stderr" || fail 'unexpected failure output'
  else
    [[ ! -s "$scratch/stderr" ]] &&
      printf '%s\n' "$expected_message" | cmp -s - "$scratch/stdout" || fail 'unexpected verdict output'
  fi
}

check_result 0 0 'Review passed.' "${pr[@]}" --provider-exec "$provider"
check_result 1 1 'Review rejected.' "${pr[@]}" --provider-exec "$provider"
check_result 77 3 'Review provider failed.' "${pr[@]}" --provider-exec "$provider"

check_ref_failure() {
  local base=$1 head=$2 message=$3
  run_buke review --base-ref "$base" --head-ref "$head" --provider-exec "$provider"
  [[ $result == 3 && ! -e "$RECEIPT" && ! -s "$scratch/stdout" ]] ||
    fail "$base / $head did not fail before invoking the provider"
  printf '%s\n' "$message" | cmp -s - "$scratch/stderr" || fail "$base / $head: unexpected diagnostic"
}

check_ref_failure missing topic 'buke: cannot resolve --base-ref to a local commit'
check_ref_failure base missing 'buke: cannot resolve --head-ref to a local commit'
check_ref_failure base unrelated 'buke: no common ancestor is available for the review refs'
check_ref_failure no-rules topic 'buke: cannot read AGENTS.md from --base-ref'

run_buke "${pr[@]}" --dry-run --provider-exec "$provider"
[[ $result == 2 && ! -e "$RECEIPT" && ! -s "$scratch/stdout" && -s "$scratch/stderr" ]] ||
  fail 'mixed PR arguments did not produce a usage error'

run_buke --help
[[ $result == 0 && ! -s "$scratch/stderr" ]] || fail 'help did not succeed'
grep -Fq 'buke review --base-ref <ref> --head-ref <ref> --dry-run' "$scratch/stdout" &&
  grep -Fq 'buke review --base-ref <ref> --head-ref <ref> --provider-exec <absolute-path>' "$scratch/stdout" ||
  fail 'help omitted local ref review forms'

# The staged form must still use working-tree rules and the staged diff.
{
  printf '=== Project rules ===\nworking directory rules\n=== Staged diff ===\n'
  git diff --cached --no-ext-diff --no-textconv --
} > "$scratch/expected"
run_buke review --dry-run
[[ $result == 0 && ! -e "$RECEIPT" && ! -s "$scratch/stderr" ]] || fail 'staged dry-run changed'
cmp -s "$scratch/expected" "$scratch/stdout" || fail 'staged input changed'
check_result 0 0 'Review passed.' review --provider-exec "$provider"
check_result 1 1 'Review rejected.' review --provider-exec "$provider"
check_result 77 3 'Review provider failed.' review --provider-exec "$provider"

run_buke "${pr[@]}" --dry-run
[[ $result == 0 && ! -s "$scratch/stderr" ]] || fail 'clean ref preview failed'
cp "$scratch/stdout" "$scratch/expected"
grep -Fxq '+head committed change' "$scratch/expected" || fail 'clean preview omitted committed change'

check_attributes_isolated() {
  local index_before
  index_before=$(git hash-object ../.git/index)
  run_buke "${pr[@]}" --dry-run
  [[ $result == 0 && ! -s "$scratch/stderr" && ! -e "$RECEIPT" ]] ||
    fail 'ref preview with checkout attributes failed'
  cmp -s "$scratch/expected" "$scratch/stdout" ||
    fail 'checkout attributes changed the committed preview'
  check_result 0 0 'Review passed.' "${pr[@]}" --provider-exec "$provider"
  [[ $(git hash-object ../.git/index) == "$index_before" ]] || fail 'ref review changed the index'
}

printf '*.txt -diff\n' > ../.gitattributes
check_attributes_isolated
git add ../.gitattributes
rm ../.gitattributes
check_attributes_isolated

printf 'Buke local ref test: PASS\n'
