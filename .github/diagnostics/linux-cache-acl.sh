#!/usr/bin/env bash
set -euo pipefail

inconclusive() { printf 'RESULT=inconclusive: %s\n' "$*" >&2; exit 2; }
fail() { printf 'RESULT=failed: %s\n' "$*" >&2; exit 1; }

candidate=923be0631708c3bcb685a0fae555d9c46c49a98e44210cea5e5d1f546837ce3e
[[ $(uname -s) == Linux ]] || inconclusive 'Linux is required'
[[ $(git rev-parse --verify HEAD^) == "$candidate" ]] ||
  inconclusive 'the diagnostic commit does not have the expected candidate as its parent'
printf 'BUKE_CANDIDATE=%s\n' "$candidate"
printf 'LINUX=%s\n' "$(uname -srmo)"

scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
mkdir -m 700 "$scratch/source" "$scratch/home" "$scratch/tmp" "$scratch/repo" "$scratch/template" "$scratch/fs-probe"
git archive "$candidate" | tar -xf - -C "$scratch/source"

export LC_ALL=C HOME="$scratch/home" TMPDIR="$scratch/tmp" XDG_CONFIG_HOME="$scratch/home/.config"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=
export PROBE_CALLS="$scratch/calls" PROBE_VERDICT="$scratch/verdict" PROBE_INPUT="$scratch/received"
printf '0\n' > "$PROBE_VERDICT"
: > "$PROBE_CALLS"

# Write/read Linux's POSIX ACL xattr directly; no package installation needed.
acl() {
  python3 -I -S - "$@" <<'PY'
import errno
import os
import stat
import struct
import sys

operation, path = sys.argv[1:]
name = "system.posix_acl_default"
other_uid = 65534 if os.getuid() != 65534 else 65533
undefined = 0xFFFFFFFF
entries = [
    (0x01, 7, undefined),  # default owner: rwx
    (0x02, 7, other_uid),  # default named user: rwx
    (0x04, 0, undefined),  # default owning group: none
    (0x10, 7, undefined),  # default mask: rwx
    (0x20, 0, undefined),  # default other: none
]
expected = struct.pack("<I", 2) + b"".join(struct.pack("<HHI", *entry) for entry in entries)
if operation == "apply":
    os.setxattr(path, name, expected)
try:
    actual = os.getxattr(path, name)
except OSError as error:
    if error.errno != errno.ENODATA:
        raise
    actual = b""
if operation == "apply" and actual != expected:
    sys.exit("default ACL did not round-trip")
if operation == "inspect" and (actual or "system.posix_acl_access" in os.listxattr(path)):
    sys.exit("the clean control already has an extended ACL")
mode = stat.S_IMODE(os.stat(path).st_mode)
print(f"{operation}: POSIX_MODE={mode:04o}")
if actual:
    print(f"DEFAULT_ACL=user::rwx,user:{other_uid}:rwx,group::---,mask::rwx,other::---")
    print(f"DEFAULT_ACL_XATTR={actual.hex()}")
else:
    print("DEFAULT_ACL=none")
PY
}

acl inspect "$scratch/fs-probe" && acl apply "$scratch/fs-probe" ||
  inconclusive 'temporary filesystem did not support the tested POSIX ACL'

provider="$scratch/mock-provider"
cat > "$provider" <<'MOCK'
#!/bin/sh
printf 'call\n' >> "$PROBE_CALLS" || exit 99
cat > "$PROBE_INPUT" || exit 99
IFS= read -r verdict < "$PROBE_VERDICT" || exit 99
exit "$verdict"
MOCK
chmod 700 "$provider"
provider_before=$(sha256sum < "$provider")
buke="$scratch/source/bin/buke"

git -C "$scratch/repo" init -q --template="$scratch/template"
cd "$scratch/repo"
printf '# Test rules\nReview staged changes only.\n' > AGENTS.md
printf 'staged fixture\n' > example.txt
git add -- example.txt
"$buke" review --dry-run > "$scratch/expected-input"
args=(review --provider-exec "$provider" --cache --cache-context linux-acl-diagnostic)

review() {
  local label=$1 before after
  before=$(wc -l < "$PROBE_CALLS")
  result=0
  "$buke" "${args[@]}" > "$scratch/stdout" 2> "$scratch/stderr" || result=$?
  after=$(wc -l < "$PROBE_CALLS")
  calls=$((after - before))
  printf '%s: exit=%d, new_mock_calls=%d, total_mock_calls=%d\n' "$label" "$result" "$calls" "$after"
  if [[ -s "$scratch/stderr" ]]; then sed -n '1p' "$scratch/stderr"; fi
}

review cold
[[ $result == 0 && $calls == 1 ]] || inconclusive 'first approval did not call the mock and pass'
cmp "$scratch/expected-input" "$PROBE_INPUT" || inconclusive 'cold mock input differs from preview'
cache_dir="$HOME/.buke-cache"
entries=("$cache_dir"/*)
[[ ${#entries[@]} == 1 && -f ${entries[0]} ]] || inconclusive 'no unique approval record was created'
entry=${entries[0]}
entry_before=$(sha256sum < "$entry")
review warm
[[ $result == 0 && $calls == 0 ]] || inconclusive 'no reusable approval in the warm control'

printf 'Approval record mode before ACL: %s\n' "$(stat -c '%a' "$entry")"
printf 'Cache directory before ACL:\n'
acl inspect "$cache_dir" || inconclusive 'could not verify the clean cache directory ACL'
mode_before=$(stat -c '%a' "$cache_dir")
printf 'Cache directory after ACL:\n'
acl apply "$cache_dir" || inconclusive 'could not write and read back an unsafe default ACL'
mode_after=$(stat -c '%a' "$cache_dir")
printf 'Cache directory traditional mode: before=%s after=%s\n' "$mode_before" "$mode_after"
if [[ $mode_before == "$mode_after" ]]; then
  printf 'POSIX_MODE_UNCHANGED=true\n'
else
  printf 'POSIX_MODE_UNCHANGED=false; the fallback cannot be attributed specifically to the ACL\n'
fi

# Change the verdict fixture, not the executable, cache context, or input.
printf '1\n' > "$PROBE_VERDICT"
"$buke" review --dry-run | cmp - "$scratch/expected-input" || inconclusive 'review input changed'
[[ $(sha256sum < "$provider") == "$provider_before" ]] || inconclusive 'mock executable changed'
review unsafe_acl
[[ $result == 1 && $calls == 1 ]] || fail 'unsafe ACL did not cause exactly one live rejection'
printf 'Review rejected.\n' | cmp - "$scratch/stdout" || fail 'unexpected rejection stdout'
[[ ! -s "$scratch/stderr" ]] || fail 'unexpected rejection stderr'
cmp "$scratch/expected-input" "$PROBE_INPUT" || fail 'live rejection received different bytes'
[[ $(sha256sum < "$entry") == "$entry_before" ]] || fail 'live rejection changed the approval record'
[[ $mode_before == "$mode_after" ]] || inconclusive 'fallback occurred but traditional permissions changed too'
printf 'RESULT=passed: unsafe Linux ACL forced a live rejection with unchanged POSIX mode\n'
