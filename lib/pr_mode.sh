prepare_pr_review() (
  local base head ancestor git_dir scratch=$3
  # Never fetch missing objects, even in a partial clone.
  export GIT_NO_LAZY_FETCH=1 GIT_ALLOW_PROTOCOL= GIT_NO_REPLACE_OBJECTS=1

  if ! base=$(git rev-parse --verify --quiet --end-of-options "$1^{commit}" 2>/dev/null); then
    printf '%s\n' 'buke: cannot resolve --base-ref to a local commit' >&2
    return 3
  fi
  if ! head=$(git rev-parse --verify --quiet --end-of-options "$2^{commit}" 2>/dev/null); then
    printf '%s\n' 'buke: cannot resolve --head-ref to a local commit' >&2
    return 3
  fi
  if ! ancestor=$(git merge-base "$base" "$head" 2>/dev/null); then
    printf '%s\n' 'buke: no common ancestor is available for the review refs' >&2
    return 3
  fi
  if ! git cat-file blob "$base:AGENTS.md" > "$scratch/rules" 2>/dev/null; then
    printf '%s\n' 'buke: cannot read AGENTS.md from --base-ref' >&2
    return 3
  fi
  # Git can consult checkout attributes even when diffing two commits.
  # Use an empty worktree and a private index populated from the trusted base.
  if ! git_dir=$(git rev-parse --absolute-git-dir 2>/dev/null); then
    printf '%s\n' 'buke: cannot locate the local Git directory' >&2
    return 3
  fi
  export GIT_INDEX_FILE="$scratch/ref-index"
  unset GIT_ATTR_SOURCE
  local -a ref_git=(git -C "$scratch" --git-dir="$git_dir" --work-tree="$scratch"
    -c core.splitIndex=false -c core.fsmonitor=false -c core.sparseCheckout=false)
  if ! "${ref_git[@]}" read-tree "$base" 2>/dev/null; then
    printf '%s\n' 'buke: cannot load attributes from --base-ref' >&2
    return 3
  fi
  if ! "${ref_git[@]}" diff --no-ext-diff --no-textconv --no-color --no-relative \
      "$ancestor" "$head" -- > "$scratch/diff" 2>/dev/null; then
    printf '%s\n' 'buke: cannot get the diff between local review refs' >&2
    return 3
  fi
)
