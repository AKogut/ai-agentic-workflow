#!/usr/bin/env bash
# Acts on a workflow of a watched repository's default branch, as the kogut
# App, and only as the rules in signals.jq name for it:
#   rerun     retries the failed jobs of the workflow's latest run
#   dispatch  starts the workflow at the head of the default branch
#   enable    turns on a workflow GitHub disabled for inactivity
# The state is collected afresh first, so the decision never rests on an old
# snapshot.
#
#   ./scripts/run-workflow.sh <repo> <workflow file> <rerun|dispatch|enable> [--dry-run]
#   ./scripts/run-workflow.sh <repo> <workflow file> dispatch [--pr <n> [--workflows]] [--input <name>=<value> ...] [--dry-run]
#   ./scripts/run-workflow.sh <repo> <workflow file> rerun --pr <n> [--workflows] [--dry-run]
#
# <workflow file> is the path the digest shows, .github/workflows/<name>.yml.
# The App's token for this carries actions: write and nothing else. A dispatch
# runs the default branch. A workflow that takes inputs is started only with at
# least one of them named, because a run with the defaults may not do the work
# that failed.
#
# --input <name>=<value>, once per input, passes inputs to a dispatch. Inputs
# reach `run:` steps and `runs-on`, so a value of kogut's choosing would be a way
# in: only a choice input that the workflow file declares, at the ref being
# started, takes a value, and only one of the options the file lists, read by
# dispatch-inputs.awk. A file it cannot read with certainty takes none.
#
# With --pr it runs the branch of one PR instead, for a check the PR itself does
# not get, such as an E2E suite that runs only by hand. Only Dependabot's and
# kogut's own PRs qualify. Such a run has the repository's secrets, which
# Dependabot's own runs do not, so the PR must be past its cooldown: for a kogut
# PR that is the one on what its lockfiles lock. A PR that changes
# .github/workflows/ needs --workflows, for the owner to see in the call. It
# refuses while a run is going on the PR's head or after one has passed there,
# and past policy.pr_run_limit runs by the App on that head. GitHub starts a
# branch, not a commit, so the branch's tip is read again just before, and one
# that is no longer the head judged here stops it. Those are the rules for this;
# signals.jq only names the cooldown.
#
# rerun --pr retries the failed jobs of the workflow's failed run on the head of
# a red PR of Dependabot's or kogut's, when signals.jq names that run in the
# PR's `retry`. A run retried once, by anyone, is not retried again, so a new
# head is the only way to another try. GitHub gives a retry the privileges the
# run had: for Dependabot's a read-only token and no Actions secrets, for
# kogut's what its first attempt already ran with. So the cooldown does not
# hold a retry.
# A retry also runs every job that depends on the failed ones, so a workflow
# that deploys to Pages would upload a second `github-pages` artifact. A run the
# rules hold back (`retry_held`: Pages, a file that could not be read, a workflow
# they cannot place) is refused with the reason. The rules read the workflow's
# file on the default branch, and a PR's run uses the file at its head, so that
# file is read too, and one that deploys to Pages there, or a read that fails,
# stops the retry.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

usage="usage: run-workflow.sh <repo> <workflow file> <rerun|dispatch|enable> [--dry-run]
       run-workflow.sh <repo> <workflow file> dispatch [--pr <n> [--workflows]] [--input <name>=<value> ...] [--dry-run]
       run-workflow.sh <repo> <workflow file> rerun --pr <n> [--workflows] [--dry-run]"
[ $# -ge 3 ] || die "$usage"
repo="$1" path="$2" action="$3" dry_run=false pr="" workflows=false inputs='{}'
shift 3
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) dry_run=true ;;
    --workflows) workflows=true ;;
    --pr)
      [ $# -ge 2 ] && [[ "$2" =~ ^[0-9]+$ ]] || die "$usage"
      pr="$2"
      shift
      ;;
    --input)
      [ $# -ge 2 ] && [[ "$2" == *=* ]] || die "$usage"
      input="${2%%=*}"
      [[ "$input" =~ ^[A-Za-z_][A-Za-z0-9_-]*$ ]] || die "not an input name: $input"
      if jq -e --arg k "$input" 'has($k)' <<<"$inputs" >/dev/null; then die "--input $input is given twice"; fi
      inputs="$(jq -c --arg k "$input" --arg v "${2#*=}" '. + {($k): $v}' <<<"$inputs")"
      shift
      ;;
    *) die "$usage" ;;
  esac
  shift
done
kogut_require_repo "$repo"
kogut_require_not_held "$repo"
[[ "$path" =~ ^\.github/workflows/[A-Za-z0-9._-]+\.ya?ml$ ]] || die "not a workflow file: $path"
case "$action" in rerun | dispatch | enable) ;; *) die "$usage" ;; esac
if [ -n "$pr" ]; then
  [ "$action" != enable ] || die "--pr goes with dispatch or rerun, not $action"
else
  [ "$workflows" = false ] || die "--workflows goes with --pr"
fi
[ "$inputs" = '{}' ] || [ "$action" = dispatch ] || die "--input goes with dispatch, not $action"
full="$(kogut_owner)/$repo"
kogut_read_env "$repo"

# A snapshot of its own, so the run's .kogut/state.json stays as it was.
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
state="$tmp/state.json"
digest="$(KOGUT_STATE="$state" "$KOGUT_ROOT/scripts/collect.sh" "$repo")"

# The workflow file as it is at a ref, in $tmp/workflow. A read that fails stops
# here with what GitHub said, so an outage or a rate limit cannot pass for a file
# without workflow_dispatch or without inputs.
read_workflow() {
  local said
  if gh api -H 'Accept: application/vnd.github.raw' "repos/$full/contents/$path?ref=$1" \
    >"$tmp/workflow" 2>"$tmp/read.err"; then
    return 0
  fi
  if grep -q 'HTTP 404' "$tmp/read.err"; then die "$repo has no $path on $1"; fi
  said="$(tail -n 1 "$tmp/read.err")"
  die "could not read $repo $path on $1 (${said:-no answer from GitHub}): nothing was done, try again"
}

# Each --input against the inputs the file read last declares, as
# dispatch-inputs.awk reads them: it must be a choice, and its value one of the
# options listed.
check_inputs() {
  local declared problem
  declared="$(awk -f "$KOGUT_ROOT/scripts/dispatch-inputs.awk" "$tmp/workflow")" ||
    die "$repo $path on $1: kogut cannot read its inputs with certainty ($declared), so it passes none"
  problem="$(jq -rn --arg declared "$declared" --argjson given "$inputs" --arg where "$path on $1" '
    [$declared | split("\n")[] | select(. != "") | split("\t")] as $rows
    | [$rows[] | select(.[0] == "input") | .[1]] as $names
    | first($given | to_entries[] | .key as $k | .value as $v
        | [$rows[] | select(.[0] == "input" and .[1] == $k) | .[2]][0] as $type
        | [$rows[] | select(.[0] == "option" and .[1] == $k) | .[2]] as $options
        | if $type == null then
            "\($k) is not an input of \($where) (it declares \(if $names == [] then "none" else $names | join(", ") end))"
          elif $type != "choice" then
            "\($k) is a \($type) input of \($where): kogut passes only a choice, whose values the file lists"
          elif $options == [] then "\($k) lists no options in \($where)"
          elif (any($options[]; . == $v) | not) then "\($k) takes one of \($options | join(", ")), not \($v)"
          else empty end)')"
  [ -z "$problem" ] || die "$repo: $problem"
}

# The inputs, as the dry run and the report show them, and the request body,
# built by jq so that no value can change its shape.
shown="$(jq -r 'to_entries | map("\(.key)=\(.value)") | join(", ")' <<<"$inputs")"
dispatch_body() {
  jq -cn --arg ref "$1" --argjson inputs "$inputs" '{ref: $ref} + (if $inputs == {} then {} else {inputs: $inputs} end)'
}

if [ -n "$pr" ]; then
  verdict="$(jq -c --arg repo "$repo" --argjson pr "$pr" --arg action "$action" '
    .repos[] | select(.name == $repo)
    | if .error then {error: .error}
      else ((.dependabot_prs + .kogut_prs)[] | select(.number == $pr))
        // {error: "not an open PR from Dependabot or kogut"} end' <<<"$digest")"
  error="$(jq -r '.error // empty' <<<"$verdict")"
  [ -z "$error" ] || die "$repo #$pr: $error"
  if [ "$action" = rerun ]; then
    held="$(jq -r '[.retry_held[]? | "run \(.run) of \(.workflow // "a workflow kogut cannot name"), as \(.reason)"] | join("; ")' <<<"$verdict")"
    [ "$(jq -r '.retry // empty' <<<"$verdict")" != "" ] ||
      die "$repo #$pr: the rules call for no retry (checks: $(jq -r '.checks' <<<"$verdict"), $(jq -r 'if has("needs") then "needs: \(.needs)" else "command: \(.command.name // "none")" end
        + if .timeline_unread == true then ", its head commit and comments could not be read: try again" else "" end' <<<"$verdict"))${held:+, and hold back $held}"
  elif [ "$(jq -r '.in_cooldown // false' <<<"$verdict")" = true ]; then
    die "$repo #$pr is still in its cooldown: a run on its branch has the repository's secrets"
  else
    # A kogut PR, the only kind with needs, waits for what its lockfiles lock.
    held="$(jq -r 'select(has("needs") and .cooldown.held == true) | .cooldown
      | [(.until // empty | "until \(.)"), ((.unread // [])[:3][] | "not dated: \(.)")]
      | if . == [] then "held" else join("; ") end' <<<"$verdict")"
    [ -z "$held" ] ||
      die "$repo #$pr is still in the cooldown on what it locks ($held): a run on its branch has the repository's secrets"
  fi
  branch="$(jq -r '.branch' <<<"$verdict")"
  head="$(jq -r '.head' <<<"$verdict")"
  [[ "$head" =~ ^[0-9a-f]{40}$ ]] || die "$repo #$pr: the snapshot has no head commit"

  # Read first, so a failed request stops here and cannot pass for "no workflows".
  files="$(gh api --paginate "repos/$full/pulls/$pr/files?per_page=100" --jq '.[].filename')"
  if grep -q '^\.github/workflows/' <<<"$files"; then
    [ "$workflows" = true ] || die "$repo #$pr changes .github/workflows/: pass --workflows"
  else
    [ "$workflows" = false ] || die "$repo #$pr changes no workflow: drop --workflows"
  fi

  workflow="$(jq -c --arg repo "$repo" --arg path "$path" \
    '.repos[] | select(.name == $repo) | [.workflows[] | select(.path == $path)][0] // empty' "$state")"
  [ -n "$workflow" ] || die "$repo: no workflow at $path"
  [ "$(jq -r '.state' <<<"$workflow")" = active ] || die "$repo $path is not active"
  id="$(jq -r '.id' <<<"$workflow")"
  name="$(jq -r '.name' <<<"$workflow")"
  bot="$(kogut_app_bot)"

  if [ "$action" = rerun ]; then
    # The workflow's runs on the head, by its id, so a run the rules hold back is
    # known here even when they could not tell which workflow it belongs to.
    runs="$(gh api "repos/$full/actions/workflows/$id/runs?head_sha=$head&per_page=100" \
      --jq '[.workflow_runs[] | {id, status, conclusion, run_attempt}]')"
    held="$(jq -r --argjson runs "$runs" \
      '[.retry_held[]? | select(.run as $id | any($runs[]; .id == $id)) | "run \(.run), as \(.reason)"] | join("; ")' <<<"$verdict")"
    [ -z "$held" ] || die "$repo #$pr: the rules hold $name back from a retry on ${head:0:7}: $held"
    failed="$(jq -c --argjson named "$(jq -c '.retry.runs' <<<"$verdict")" '[.[] | select(.id as $id | $named | index($id))]' <<<"$runs")"
    [ "$(jq 'length' <<<"$failed")" -gt 0 ] || die "$repo #$pr: $name has no failed run on ${head:0:7}"
    jq -e 'all(.[]; .status == "completed")' <<<"$failed" >/dev/null ||
      die "$repo #$pr: $name is already running on ${head:0:7}"
    jq -e 'all(.[]; .run_attempt == 1)' <<<"$failed" >/dev/null ||
      die "$repo #$pr: $name was already retried on ${head:0:7}, so this is the owner's call"
    # The rules judged the file on the default branch; the run used the PR's.
    read_workflow "$head"
    if grep -Eq '^[^#]*actions/(deploy-pages|upload-pages-artifact)' "$tmp/workflow"; then
      die "$repo #$pr: $path deploys to Pages at ${head:0:7}, so a retry would run its Pages jobs again and add a second artifact of the same name"
    fi

    # Checked before use: an empty GH_TOKEN would make gh act as the owner.
    token="$(kogut_app_token "$repo" '{"actions":"write"}')"
    [ -n "$token" ] || die "no token from the kogut App for $repo"

    if [ "$dry_run" = true ]; then
      echo "would rerun: the failed jobs of $name ($path) on $repo #$pr at ${head:0:7}"
      echo "not run: --dry-run (would act as $bot)"
      exit 0
    fi

    for run in $(jq -r '.[].id' <<<"$failed"); do
      GH_TOKEN="$token" gh api -X POST "repos/$full/actions/runs/$run/rerun-failed-jobs" --silent
      echo "retried the failed jobs of $name on $repo #$pr as $bot: https://github.com/$full/actions/runs/$run"
    done
    exit 0
  fi

  read_workflow "$branch"
  grep -Eq '^[^#]*workflow_dispatch' "$tmp/workflow" || die "$repo $path cannot be started by hand on $branch"
  [ "$inputs" = '{}' ] || check_inputs "$branch"

  runs="$(gh api "repos/$full/actions/workflows/$id/runs?head_sha=$head&per_page=100" \
    --jq '[.workflow_runs[] | {status, conclusion, by: .triggering_actor.login}]')"
  jq -e 'any(.[]; .status != "completed") | not' <<<"$runs" >/dev/null ||
    die "$repo #$pr: $name is already running on ${head:0:7}"
  jq -e 'any(.[]; .conclusion == "success") | not' <<<"$runs" >/dev/null ||
    die "$repo #$pr: $name already passed on ${head:0:7}"
  limit="$(kogut_policy pr_run_limit)"
  jq -e --arg bot "$bot" --argjson limit "$limit" '[.[] | select(.by == $bot)] | length < $limit' <<<"$runs" >/dev/null ||
    die "$repo #$pr: $bot already ran $name $limit times on ${head:0:7}, so this is the owner's call"

  # Checked before use: an empty GH_TOKEN would make gh act as the owner.
  token="$(kogut_app_token "$repo" '{"actions":"write"}')"
  [ -n "$token" ] || die "no token from the kogut App for $repo"

  # The last read before the dispatch, so that a push since the collection does
  # not run code nobody judged with the repository's secrets.
  tip="$(gh api "repos/$full/git/ref/heads/$branch" --jq .object.sha)" ||
    die "$repo #$pr: the tip of $branch could not be read: nothing was started, try again"
  [ "$tip" = "$head" ] ||
    die "$repo #$pr: $branch moved from ${head:0:7} to ${tip:0:7} since it was judged: nothing was started, run this again"

  if [ "$dry_run" = true ]; then
    echo "would dispatch: $name ($path) on $repo #$pr, branch $branch at ${head:0:7}"
    [ -z "$shown" ] || echo "inputs: $shown"
    echo "not run: --dry-run (would act as $bot)"
    exit 0
  fi

  dispatch_body "$branch" |
    GH_TOKEN="$token" gh api -X POST "repos/$full/actions/workflows/$id/dispatches" --input - --silent
  echo "started $name on $repo #$pr, branch $branch at ${head:0:7}${shown:+, with $shown}, as $bot: https://github.com/$full/actions/workflows/${path##*/}"
  exit 0
fi

verdict="$(jq -c --arg repo "$repo" --arg path "$path" '
  .repos[] | select(.name == $repo)
  | if .error then {error: .error}
    else ([(.ci_failing + .workflows_disabled)[] | select(.path == $path)][0]
          // {error: "not a red or disabled workflow on the default branch"}) + {branch: .default_branch} end' <<<"$digest")"

error="$(jq -r '.error // empty' <<<"$verdict")"
[ -z "$error" ] || die "$repo $path: $error"
# A workflow that takes inputs is not started with their defaults, so the rules
# name a reason for a run and no action (`dispatch_with_inputs`). A dispatch with
# an input named is the run they leave room for.
proposed="$(jq -r --argjson given "$inputs" '
  .action.name // (if .dispatch_with_inputs != null and $given != {} then "dispatch" else empty end)' <<<"$verdict")"
held="$(jq -r '.held // empty' <<<"$verdict")"
[ "$proposed" = "$action" ] || die "$repo $path: the rules call for ${proposed:-no action}, not $action${held:+: $held}"
id="$(jq -r '.id' <<<"$verdict")"
[[ "$id" =~ ^[0-9]+$ ]] || die "$repo $path: the snapshot has no workflow id"
run="$(jq -r '.latest_run.id // empty' <<<"$verdict")"
branch="$(jq -r '.branch' <<<"$verdict")"
name="$(jq -r '.name' <<<"$verdict")"
reason="$(jq -r '(.action // .dispatch_with_inputs).reason' <<<"$verdict")"
if [ "$inputs" != '{}' ]; then
  read_workflow "$branch"
  check_inputs "$branch"
fi

# Checked before use: an empty GH_TOKEN would make gh act as the owner.
token="$(kogut_app_token "$repo" '{"actions":"write"}')"
[ -n "$token" ] || die "no token from the kogut App for $repo"

if [ "$dry_run" = true ]; then
  echo "would $action: $name ($path) on $repo, $reason"
  [ -z "$shown" ] || echo "inputs: $shown"
  echo "not run: --dry-run (would act as $(kogut_app_bot))"
  exit 0
fi

page="https://github.com/$full/actions/workflows/${path##*/}"
case "$action" in
  rerun)
    [[ "$run" =~ ^[0-9]+$ ]] || die "$repo $path: no run to retry"
    GH_TOKEN="$token" gh api -X POST "repos/$full/actions/runs/$run/rerun-failed-jobs" --silent
    echo "retried the failed jobs of $name as $(kogut_app_bot): https://github.com/$full/actions/runs/$run"
    ;;
  dispatch)
    dispatch_body "$branch" |
      GH_TOKEN="$token" gh api -X POST "repos/$full/actions/workflows/$id/dispatches" --input - --silent
    echo "started $name on $branch${shown:+ with $shown} as $(kogut_app_bot): $page"
    ;;
  enable)
    GH_TOKEN="$token" gh api -X PUT "repos/$full/actions/workflows/$id/enable" --silent
    echo "enabled $name as $(kogut_app_bot): $page"
    ;;
esac
