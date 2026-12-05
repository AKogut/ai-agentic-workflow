#!/usr/bin/env bash
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

[ $# -eq 2 ] || die "usage: fix-diff.sh <repo> <slug>"
repo="$1" slug="$2"
kogut_require_repo "$repo"
[[ "$slug" =~ ^[a-z0-9][a-z0-9-]{1,48}$ ]] || die "not a fix slug: $slug"
worktree="$KOGUT_HOME/.kogut/fixes/$repo/$slug"
[ -d "$worktree" ] || die "there is no fix $repo/$slug"

from=HEAD
if [ -f "$worktree.pr" ]; then
  base="$(jq -r '.base // empty' "$worktree.pr")"
  if [ -n "$base" ]; then
    [[ "$base" =~ ^[0-9a-f]{40}$ ]] || die "the refresh of $repo/$slug names no commit of a base branch"
    from="$base"
  fi
fi

index_dir="$(mktemp -d)"
trap 'rm -rf "$index_dir"' EXIT
export GIT_INDEX_FILE="$index_dir/index"
git -C "$worktree" read-tree HEAD
git -C "$worktree" add -A
git -C "$worktree" diff --cached --stat "$from"
echo "--- diff"
git -C "$worktree" diff --cached "$from"
