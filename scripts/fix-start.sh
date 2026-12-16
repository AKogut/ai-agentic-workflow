#!/usr/bin/env bash
# Starts a fix: a worktree of a watched repository where the model edits files.
# Nothing leaves the machine until open-fix-pr.sh or update-fix-pr.sh, which
# the owner approves.
#
#   ./scripts/fix-start.sh <repo> <slug>             # a new fix, at the default branch
#   ./scripts/fix-start.sh <repo> --pr <number>      # a follow-up to one of kogut's PRs
#   ./scripts/fix-start.sh <repo> --pr <number> --refresh   # the same, for a PR in conflict
#   ./scripts/fix-start.sh <repo> <slug> --discard   # removes the fix again
#
# A new fix starts from the default branch as it is on GitHub. A follow-up
# starts from the head of kogut's open PR, and its slug is the PR's branch
# kogut/<slug>. The worktree is .kogut/fixes/<repo>/<slug>/, and the text goes
# next to it in .kogut/fixes/<repo>/<slug>.md: the title on the first line, a
# blank line, then the body (for a follow-up: the commit message, then the
# comment for the PR). The checkout is detached and nothing is committed
# locally: the commit is made on GitHub, as the kogut App.
#
# A follow-up also records, in .kogut/fixes/<repo>/<slug>.pr, the head it starts
# from and when the owner last spoke on the PR, by GitHub's own dates, so that
# update-fix-pr.sh can tell when the owner has written since.
#
# --refresh is for a PR that conflicts with its base. A commit on top of its
# head cannot settle that, because GitHub measures the conflict from the commit
# where the branch left the base. So the tip of the base is merged into the
# worktree, uncommitted and with no hook run, and update-fix-pr.sh pushes the
# result as a merge commit whose second parent is that tip: the branch still
# only moves forward. A lockfile in conflict is never merged by hand: the base's
# is taken, and fix-lockfile.sh writes the fix's part of it again. Whatever else
# is in conflict is listed for the model to resolve in the worktree.
#
# One fix at a time per repository, so agents running in parallel cannot write to
# the same one: while a worktree exists, a new start in that repository is
# refused. The check and the creation hold a lock, so two starts cannot both pass.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

usage="usage: fix-start.sh <repo> <slug> [--discard] | fix-start.sh <repo> --pr <number> [--refresh]"
[ $# -ge 2 ] && [ $# -le 4 ] || die "$usage"
repo="$1"
kogut_require_repo "$repo"
dir="$(kogut_repo_path "$repo")"
[ -d "$dir/.git" ] || die "no local clone of $repo at $dir"
slug_re='^[a-z0-9][a-z0-9-]{1,48}$'

# Takes the repository for this start, or dies naming the fix already in it.
claim_repo() {
  local lock="$KOGUT_HOME/.kogut/fixes/$repo.lock" busy
  mkdir -p "$KOGUT_HOME/.kogut/fixes"
  mkdir "$lock" 2>/dev/null || die "another start in $repo is running; try again (or remove $lock if none is)"
  # shellcheck disable=SC2064 # the path is fixed now, on purpose
  trap "rmdir '$lock'" EXIT
  busy="$(kogut_fix_worktrees "$repo" | paste -sd, -)"
  [ -z "$busy" ] || die "a fix is already in progress in $repo: $busy. Finish it, or discard it with fix-start.sh $repo <slug> --discard"
}

if [ "$2" = --pr ]; then
  [ $# -ge 3 ] || die "$usage"
  refresh=false
  if [ $# -eq 4 ]; then
    [ "$4" = --refresh ] || die "$usage"
    refresh=true
  fi
  number="$3"
  [[ "$number" =~ ^[0-9]+$ ]] || die "PR number must be numeric: $number"
  kogut_read_env "$repo"
  pr="$(gh pr view "$number" -R "$(kogut_owner)/$repo" --json state,author,headRefName,headRefOid,baseRefName,reviews,comments)"
  [ "$(jq -r '.state' <<<"$pr")" = OPEN ] || die "#$number is not open"
  [ "$(jq -r '.author.login' <<<"$pr")" = "app/$(kogut_app_slug)" ] || die "#$number is not kogut's PR"
  branch="$(jq -r '.headRefName' <<<"$pr")"
  head="$(jq -r '.headRefOid' <<<"$pr")"
  spoke="$(kogut_owner_words "$pr" | jq -r 'last | .at // ""')"
  slug="${branch#kogut/}"
  [ "$branch" = "kogut/$slug" ] && [[ "$slug" =~ $slug_re ]] || die "#$number is on $branch, not on a kogut/<slug> branch"
  worktree="$KOGUT_HOME/.kogut/fixes/$repo/$slug"
  [ ! -e "$worktree" ] || die "fix $repo/$slug already exists at $worktree; open it or discard it"
  claim_repo
  git -C "$dir" fetch --quiet origin "refs/pull/$number/head"
  [ "$(git -C "$dir" rev-parse FETCH_HEAD)" = "$head" ] || die "#$number moved while it was fetched; start again"
  mkdir -p "$(dirname "$worktree")"
  if [ "$refresh" = true ]; then
    base_branch="$(jq -r '.baseRefName' <<<"$pr")"
    git -C "$dir" fetch --quiet origin "$base_branch"
    base="$(git -C "$dir" rev-parse FETCH_HEAD)"
    ! git -C "$dir" merge-base --is-ancestor "$base" "$head" ||
      die "#$number already holds $base_branch at ${base:0:7}: there is nothing to refresh"
  fi
  git -C "$dir" worktree add --quiet --detach "$worktree" "$head"
  if [ "$refresh" = false ]; then
    # update-fix-pr.sh reads this to push on top of exactly this head, and only
    # while the owner has written nothing new.
    jq -n --argjson n "$number" --arg h "$head" --arg s "$spoke" '{number: $n, head: $h, owner_spoke: $s}' >"$worktree.pr"
    echo "worktree: $worktree"
    echo "follows up: #$number at ${head:0:7}, branch $branch"
    echo "text: $worktree.md (the commit message, a blank line, then the comment for the PR)"
    exit 0
  fi

  # The merge stops before a commit, and none of the repository's hooks run.
  # git asks who the committer is before it merges anything, and on a machine
  # with no identity set it stops there, so it is given a name here. Nothing is
  # committed, so that name is written nowhere.
  merged="$(git -C "$worktree" -c core.hooksPath=/dev/null -c user.name=kogut -c user.email=kogut@localhost \
    merge --no-commit --no-ff --quiet "$base" 2>&1)" || true
  if [ "$(git -C "$worktree" rev-parse -q --verify MERGE_HEAD || true)" != "$base" ]; then
    git -C "$dir" worktree remove --force "$worktree"
    die "$base_branch at ${base:0:7} could not be merged into #$number, so nothing was started: $(tail -n 1 <<<"$merged")"
  fi
  lockfiles='[]' conflicts='[]'
  unmerged="$(kogut_paths "$worktree" diff --name-only --diff-filter=U)"
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    case "${path##*/}" in
      package-lock.json | pnpm-lock.yaml)
        if git -C "$worktree" cat-file -e "$base:$path" 2>/dev/null; then
          git -C "$worktree" checkout --quiet "$base" -- "$path"
          lockfiles="$(jq -c --arg p "$path" '. + [$p]' <<<"$lockfiles")"
          continue
        fi
        ;;
    esac
    conflicts="$(jq -c --arg p "$path" '. + [$p]' <<<"$conflicts")"
  done <<<"$unmerged"
  # update-fix-pr.sh reads this to push on top of exactly this head, as a merge
  # of exactly this commit of the base.
  jq -n --argjson n "$number" --arg h "$head" --arg s "$spoke" --arg b "$base" --arg bb "$base_branch" \
    --argjson conflicts "$conflicts" --argjson lockfiles "$lockfiles" \
    '{number: $n, head: $h, owner_spoke: $s, base: $b, base_branch: $bb, conflicts: $conflicts, lockfiles: $lockfiles}' >"$worktree.pr"
  echo "worktree: $worktree"
  echo "follows up: #$number at ${head:0:7}, branch $branch"
  echo "merged in: $base_branch at ${base:0:7}, not committed"
  jq -r --arg repo "$repo" --arg slug "$slug" --arg b "$base_branch" '.[] |
    "lockfile: \(.) is now as on \($b); add what the fix needs with ./scripts/fix-lockfile.sh \($repo) \($slug)\(if contains("/") then " " + sub("/[^/]*$"; "") else "" end)"' <<<"$lockfiles"
  jq -r '.[] | "in conflict: \(.) (resolve it in the worktree)"' <<<"$conflicts"
  [ "$lockfiles$conflicts" != '[][]' ] || echo "no conflict was left to resolve"
  echo "text: $worktree.md (the commit message, a blank line, then the comment for the PR)"
  exit 0
fi

slug="$2"
# The slug becomes the branch kogut/<slug>, so it stays short and plain.
[[ "$slug" =~ $slug_re ]] || die "slug must be lowercase letters, digits and dashes: $slug"
worktree="$KOGUT_HOME/.kogut/fixes/$repo/$slug"

if [ $# -eq 3 ]; then
  [ "$3" = --discard ] || die "$usage"
  [ -d "$worktree" ] || die "there is no fix $repo/$slug"
  git -C "$dir" worktree remove --force "$worktree"
  rm -f "$worktree.md" "$worktree.pr"
  echo "discarded: $repo/$slug"
  exit 0
fi

[ ! -e "$worktree" ] || die "fix $repo/$slug already exists at $worktree; open it or discard it"
claim_repo
branch="$(kogut_default_branch "$repo")"
git -C "$dir" fetch --quiet origin "$branch"
mkdir -p "$(dirname "$worktree")"
git -C "$dir" worktree add --quiet --detach "$worktree" "origin/$branch"
echo "worktree: $worktree"
echo "base: $branch at $(git -C "$worktree" rev-parse --short HEAD)"
echo "PR text: $worktree.md (title, a blank line, then the body)"
