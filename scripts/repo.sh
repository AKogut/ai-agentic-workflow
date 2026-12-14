#!/usr/bin/env bash
# Read-only look into a watched repository as of its default branch on GitHub,
# never the working copy, which may be on any branch with any local edits.
#
#   ./scripts/repo.sh <repo> grep [--lockfiles] <extended-regex> [pathspec ...]
#   ./scripts/repo.sh <repo> show <path>
#   ./scripts/repo.sh <repo> ls [dir]
#   ./scripts/repo.sh <repo> log [path]
#
# Reads the local clone from kogut.config.json. The fetch updates only the
# remote-tracking ref, so the working tree is left alone.
#
# grep leaves the npm, pnpm and Yarn lockfiles out, since a package's name there
# says nothing about the code that uses it. grep --lockfiles searches only them,
# and names the entry each line belongs to (lockfile-lines.awk), to find what
# holds a transitive dependency in a range: a package, or a workspace project.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

usage="usage: repo.sh <repo> grep [--lockfiles] <regex> [pathspec ...] | show <path> | ls [dir] | log [path]"
[ $# -ge 2 ] || die "$usage"
repo="$1" cmd="$2"
shift 2
kogut_require_repo "$repo"
dir="$(kogut_repo_path "$repo")"
[ -d "$dir/.git" ] || die "no local clone of $repo at $dir"

branch="$(kogut_default_branch "$repo")"
git -C "$dir" fetch --quiet origin "$branch"
ref="origin/$branch"

# Caps output without closing the pipe early, which would kill git with
# SIGPIPE under pipefail.
cap() { awk -v max="$1" 'NR <= max { print } END { if (NR > max) print "... " NR - max " more lines" }'; }

lockfiles='(^|/)(package-lock\.json|npm-shrinkwrap\.json|yarn\.lock|pnpm-lock\.yaml)$'

case "$cmd" in
  grep)
    in_lockfiles=false
    if [ "${1:-}" = --lockfiles ]; then
      in_lockfiles=true
      shift
    fi
    [ $# -ge 1 ] || die "$usage"
    pattern="$1"
    shift
    [ $# -gt 0 ] || set -- .
    if ! "$in_lockfiles"; then
      git -C "$dir" grep -n -I -E -e "$pattern" "$ref" -- "$@" \
        ':(exclude,glob)**/package-lock.json' ':(exclude,glob)**/npm-shrinkwrap.json' \
        ':(exclude,glob)**/yarn.lock' ':(exclude,glob)**/pnpm-lock.yaml' \
        | sed "s#^$ref:##" | cap 200 || echo "(no matches outside lockfiles; grep --lockfiles searches them)"
      exit 0
    fi
    # The files first, so that a pathspec can name a directory or a lockfile.
    files="$(git -C "$dir" grep -l -I -E -e "$pattern" "$ref" -- "$@" | sed "s#^$ref:##" | grep -E "$lockfiles" || true)"
    [ -n "$files" ] || { echo "(no matches in lockfiles)"; exit 0; }
    printf '%s\n' "$files" | while IFS= read -r file; do
      {
        git -C "$dir" grep -n -I -E -e "$pattern" "$ref" -- ":(literal)$file" \
          | awk -v prefix="$ref:$file:" '{ s = substr($0, length(prefix) + 1); sub(/:.*/, "", s); print s }'
        echo --
        git -C "$dir" show "$ref:$file"
      } | awk -v path="$file" -f "$KOGUT_ROOT/scripts/lockfile-lines.awk"
    done | cap 200
    ;;
  show)
    [ $# -eq 1 ] || die "$usage"
    git -C "$dir" show "$ref:$1" | cap 400
    ;;
  ls)
    git -C "$dir" ls-tree --name-only "$ref:${1:-}"
    ;;
  log)
    git -C "$dir" log -30 --date=short --format='%h %ad %s' "$ref" -- "${1:-.}"
    ;;
  *)
    die "$usage"
    ;;
esac
