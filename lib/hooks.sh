resolve_hooks_dir() {
  local action=$1 root git_dir common_dir hooks_dir
  root=$(git rev-parse --show-toplevel) || return 1
  git_dir=$(git rev-parse --absolute-git-dir) || return 1
  common_dir=$(git rev-parse --git-common-dir) || return 1
  if [[ ! -d "$root/.git" || -L "$root/.git" ||
        ! "$git_dir" -ef "$root/.git" || ! "$common_dir" -ef "$root/.git" ]]; then
    printf 'buke: %s requires a standard .git directory; linked worktrees are not supported\n' "$action" >&2
    return 1
  fi
  # GIT_CONFIG redirects only git config, not the config used by Git hooks.
  if (unset GIT_CONFIG; git config --get-all core.hooksPath) >/dev/null; then
    printf 'buke: cannot %s while core.hooksPath is configured\n' "$action" >&2
    return 1
  elif [[ $? -ne 1 ]]; then
    printf '%s\n' 'buke: cannot check core.hooksPath' >&2
    return 1
  fi

  hooks_dir="$root/.git/hooks"
  if [[ -L "$hooks_dir" ]]; then
    printf 'buke: cannot %s into a symlinked hooks directory\n' "$action" >&2
    return 1
  fi
  printf '%s\n' "$hooks_dir"
}

render_hook() {
  printf '#!/usr/bin/env bash\nexec %q review --provider-exec %q\n' "$1" "$2"
}

install_hook() (
  local provider=$1 hooks_dir hook buke_path scratch
  validate_provider "$provider" || exit $?
  hooks_dir=$(resolve_hooks_dir install) || exit 1
  hook="$hooks_dir/pre-commit"
  if [[ -e "$hook" || -L "$hook" ]]; then
    printf '%s\n' 'buke: pre-commit hook already exists' >&2
    exit 1
  fi

  buke_path=$(buke_executable_path) || exit 1
  mkdir -p -- "$hooks_dir" || exit 1
  scratch=$(mktemp -d "$hooks_dir/.buke-install.XXXXXXXX") || exit 1
  trap 'rm -rf -- "$scratch"' EXIT

  render_hook "$buke_path" "$provider" > "$scratch/pre-commit" || exit 1
  chmod +x "$scratch/pre-commit" || exit 1
  # Link the completed file into place without replacing an existing entry.
  ln -- "$scratch/pre-commit" "$hooks_dir/"
)

uninstall_hook() {
  local provider=$1 hooks_dir hook buke_path
  if [[ $provider != /* ]]; then
    printf '%s\n' 'buke: --provider-exec requires an absolute path for uninstall' >&2
    return 2
  fi
  hooks_dir=$(resolve_hooks_dir uninstall) || return 1
  hook="$hooks_dir/pre-commit"
  if [[ ! -e "$hook" && ! -L "$hook" ]]; then
    printf '%s\n' 'buke: pre-commit hook does not exist' >&2
    return 1
  fi
  if [[ -L "$hook" || ! -f "$hook" ]]; then
    printf '%s\n' 'buke: pre-commit hook is not a regular file or is a symlink' >&2
    return 1
  fi
  buke_path=$(buke_executable_path) || return 1
  if ! cmp -s "$hook" <(render_hook "$buke_path" "$provider"); then
    printf '%s\n' 'buke: pre-commit hook does not match the hook for this Buke and provider' >&2
    return 1
  fi
  rm -- "$hook"
}
