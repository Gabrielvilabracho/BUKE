review_approved() {
  printf '%s\n' 'Review passed.'
  return 0
}

run_review_provider() {
  local provider=$1 input=$2

  # Use execv so an unrecognized executable is not interpreted by Bash.
  command python3 -I -S -c '
import os
import sys

try:
    os.execv(sys.argv[1], sys.argv[1:])
except OSError:
    sys.exit(126)
' "$provider" < "$input" > /dev/null 2>&1
  case $? in
    0) review_approved ;;
    1) printf '%s\n' 'Review rejected.'; return 1 ;;
    *) printf '%s\n' 'Review provider failed.' >&2; return 3 ;;
  esac
}
