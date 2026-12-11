#!/usr/bin/env bash
set -eu

fail() {
  printf 'Buke e2e: %s\n' "$*" >&2
  exit 1
}

root=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P) ||
  fail 'cannot locate the Buke checkout'
temp_base=$(CDPATH= cd -- "${TMPDIR:-/tmp}" && pwd -P) ||
  fail 'cannot locate the temporary directory'
case "$temp_base/" in
  "$root/"*) fail 'TMPDIR must be outside the Buke checkout' ;;
esac
scratch=$(mktemp -d "$temp_base/buke-e2e.XXXXXXXX") ||
  fail 'cannot create the temporary directory'
trap 'rm -rf -- "$scratch"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

command -v git >/dev/null || fail 'missing prerequisite: Git with git hook run'
command -v python3 >/dev/null || fail 'missing prerequisite: Python 3 for --provider-exec'
git_env=$(git rev-parse --local-env-vars) || fail 'cannot determine which Git environment variables to isolate'
while IFS= read -r name; do
  unset "$name"
done <<< "$git_env"

export LC_ALL=C HOME="$scratch/home" XDG_CONFIG_HOME="$scratch/home/.config"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$scratch/empty.gitconfig"
export TMPDIR="$scratch/tmp" RECEIPT="$scratch/provider-input"
tool_dir="$scratch/Buke's \"tool\""
repo="$scratch/project's \"repo\""
buke="$tool_dir/bin/buke"
provider="$scratch/provider's \"mock\""
mkdir -p "$HOME" "$TMPDIR" "$scratch/template" "$tool_dir/bin" "$tool_dir/lib" "$repo/nested" ||
  fail 'cannot create fixture directories'
: > "$GIT_CONFIG_GLOBAL" || fail 'cannot create isolated Git configuration'
cp -p "$root/bin/buke" "$buke" &&
  cp "$root/lib/hooks.sh" "$root/lib/providers.sh" "$tool_dir/lib/" ||
  fail 'cannot copy the Buke CLI and modules'
[[ -x "$buke" ]] || fail 'the Buke executable is not executable'

cat > "$provider" <<'EOF' || fail 'cannot write the mock provider'
#!/bin/sh
cat > "$RECEIPT" || exit 99
exit "$MOCK_STATUS"
EOF
chmod +x "$provider" || fail 'cannot make the mock provider executable'

git -C "$repo" init -q --template="$scratch/template" || fail 'cannot initialize the temporary repository'
cd -- "$repo/nested" || fail 'cannot enter the nested working directory'
git hook run -h > "$scratch/hook-help" 2>&1 || :
grep -Fq 'usage: git hook run' "$scratch/hook-help" ||
  fail 'missing prerequisite: this Git does not support git hook run'

printf '# Test rules\nOnly review staged changes.\n' > ../AGENTS.md ||
  fail 'cannot write the rules fixture'
printf 'staged version\n' > ../example.txt && git add -- ../example.txt ||
  fail 'cannot stage the fixture change'
printf 'unstaged version\n' > ../example.txt || fail 'cannot write the unstaged edit'
{
  printf '=== Project rules ===\n' &&
    cat ../AGENTS.md &&
    printf '=== Staged diff ===\n' &&
    git diff --cached --no-ext-diff --no-textconv --
} > "$scratch/expected-input" || fail 'cannot construct the expected review input'

hook="$repo/.git/hooks/pre-commit"
"$buke" install --provider-exec "$provider" || fail 'install failed from the nested directory'
[[ -f "$hook" && ! -L "$hook" && -x "$hook" ]] || fail 'install did not create an executable pre-commit file'

check_review() {
  local mock_status=$1 expected_status=$2 message=$3 actual_status=0
  rm -f -- "$RECEIPT" || fail 'cannot reset captured provider input'
  MOCK_STATUS="$mock_status" git hook run pre-commit > "$scratch/stdout" 2> "$scratch/stderr" ||
    actual_status=$?
  [[ "$actual_status" == "$expected_status" ]] ||
    fail "provider exit $mock_status: expected Git exit $expected_status, got $actual_status"
  printf '%s\n' "$message" > "$scratch/expected" || fail 'cannot write the expected message'
  cat "$scratch/stdout" "$scratch/stderr" > "$scratch/actual" &&
    cmp -s "$scratch/expected" "$scratch/actual" ||
    fail "provider exit $mock_status: expected only '$message' in Git output"
  [[ -f "$RECEIPT" ]] || fail "provider exit $mock_status: mock did not capture input"
  grep -Fxq -- '+staged version' "$RECEIPT" ||
    fail "provider exit $mock_status: staged change missing from input"
  if grep -Fq -- 'unstaged version' "$RECEIPT"; then
    fail "provider exit $mock_status: unstaged edit leaked into input"
  fi
  cmp -s "$scratch/expected-input" "$RECEIPT" ||
    fail "provider exit $mock_status: input did not match the project rules and staged diff byte for byte"
  printf 'provider %s -> Git %s: %s\n' "$mock_status" "$actual_status" "$message"
}

check_review 0 0 'Review passed.'
check_review 1 1 'Review rejected.'
check_review 77 3 'Review provider failed.'

check_direct_review() {
  local label=$1
  shift
  rm -f -- "$RECEIPT" || fail 'cannot reset captured provider input'
  MOCK_STATUS=0 "$@" review --provider-exec "$provider" \
    > "$scratch/stdout" 2> "$scratch/stderr" || fail "$label: review did not exit 0"
  printf '%s\n' 'Review passed.' | cmp -s - "$scratch/stdout" ||
    fail "$label: unexpected stdout"
  [[ ! -s "$scratch/stderr" ]] || fail "$label: unexpected stderr"
  cmp -s "$scratch/expected-input" "$RECEIPT" ||
    fail "$label: provider input did not match"
}

minpath="$scratch/review-path"
mkdir "$minpath" || fail 'cannot create restricted PATH fixture'
for utility in bash git mktemp cat tail cmp python3 rm; do
  utility_path=$(command -v "$utility") || fail "missing prerequisite: $utility"
  ln -s "$utility_path" "$minpath/$utility" ||
    fail "cannot set up restricted PATH: $utility"
done
check_direct_review 'review without dirname on PATH' env PATH="$minpath" "$buke"

ln -s "$buke" "$PWD/"$'review-target\n' &&
  ln -s $'review-target\n' "$PWD/review-link" ||
  fail 'cannot create relative symlink chain'
check_direct_review 'relative symlink target ending in newline' ./review-link

hook_mode() {
  local listing
  listing=$(ls -ld "$1") || return 1
  printf '%s\n' "${listing%% *}"
}
cp "$hook" "$scratch/installed-hook" || fail 'cannot snapshot installed hook content'
before_mode=$(hook_mode "$hook") || fail 'cannot read installed hook permissions'
if "$buke" install --provider-exec "$provider" > "$scratch/stdout" 2> "$scratch/stderr"; then
  fail 'duplicate install unexpectedly succeeded'
fi
grep -Fq 'pre-commit hook already exists' "$scratch/stderr" ||
  fail 'duplicate install did not report the existing hook'
cmp -s "$hook" "$scratch/installed-hook" || fail 'duplicate install changed the hook contents'
after_mode=$(hook_mode "$hook") || fail 'cannot read hook permissions after duplicate install'
[[ "$before_mode" == "$after_mode" ]] || fail 'duplicate install changed the hook permissions'

"$buke" uninstall --provider-exec "$provider" || fail 'uninstall failed'
[[ ! -e "$hook" && ! -L "$hook" ]] || fail 'pre-commit still exists after uninstall'
commits=$(git rev-list --all --count) || fail 'cannot count commits in the temporary repository'
[[ "$commits" == 0 ]] || fail "expected no commits, found $commits"
printf 'Buke e2e: PASS (hook removed; 0 commits)\n'
