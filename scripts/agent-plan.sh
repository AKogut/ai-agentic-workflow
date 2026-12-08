#!/usr/bin/env bash
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

usage="usage: agent-plan.sh <sweep|analyze|tasks|ideas> [--state | repo ...]"
[ $# -ge 1 ] || die "$usage"
mode="$1"
shift
case "$mode" in sweep | analyze | tasks | ideas) ;; *) die "$usage" ;; esac
limit="$(jq '.policy.parallel_agents // 1' "$KOGUT_CONFIG")"

if [ "$mode" = ideas ]; then
  [ "${1:-}" != --state ] || die "ideas reads only what a scout needs, never the snapshot: name repositories, or none for every one"
  repos=("$@")
  for repo in "$@"; do kogut_require_repo "$repo"; done
  if [ ${#repos[@]} -eq 0 ]; then
    while IFS= read -r repo; do repos+=("$repo"); done < <(kogut_repos)
  fi
  creator="$(jq -rn --arg b "$(kogut_app_bot)" '$b | @uri')"
  entries='[]'
  for repo in "${repos[@]}"; do
    enabled=false held='' missing='' open=0 error=''
    if kogut_feature_enabled "$repo"; then enabled=true; fi
    if [ "$enabled" = true ]; then
      held="$(kogut_held "$repo")" || held=''
      if [ -z "$held" ]; then
        missing="$(kogut_app_missing "$repo")" || missing=''
      fi
      if [ -z "$held" ] && [ -z "$missing" ]; then
        if ! open="$( (kogut_read_env "$repo" &&
          gh api --paginate "repos/$(kogut_owner)/$repo/issues?state=open&labels=kogut-idea&creator=$creator&per_page=100" \
            --jq '.[] | select(.pull_request == null) | .number' | jq -s length) 2>/dev/null)" || [ -z "$open" ]; then
          open=0 error="the open kogut-idea issues could not be read"
        fi
      fi
    fi
    # shellcheck disable=SC2016 # these are jq's variables
    entries="$(jq -c --arg name "$repo" --argjson enabled "$enabled" --arg held "$held" --arg missing "$missing" \
      --argjson open "$open" --arg error "$error" \
      'def given: if . == "" then null else . end;
       . + [{name: $name, enabled: $enabled, held: ($held | given), missing: ($missing | given), open: $open, error: ($error | given)}]' \
      <<<"$entries")"
  done
  # shellcheck disable=SC2016 # these are jq's variables
  jq -n --argjson repos "$entries" --argjson policy "$(jq -c '.policy.ideas // null' "$KOGUT_CONFIG")" --argjson limit "$limit" \
    '{mode: "ideas", repos: $repos, policy: $policy, limit: $limit}' |
    jq -f "$KOGUT_ROOT/scripts/agent-plan.jq"
  exit 0
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
if [ "${1:-}" = --state ]; then
  [ $# -eq 1 ] || die "--state plans from the snapshot collect.sh saved, for the repositories it covered: name none"
  state="$(kogut_fresh_snapshot)"
  jq -c -f "$KOGUT_ROOT/scripts/signals.jq" "$state" >"$tmp/digest.json"
else
  KOGUT_STATE="$tmp/state.json" "$KOGUT_ROOT/scripts/collect.sh" "$@" >"$tmp/digest.json"
fi

holds='{}' busy='{}'
while IFS= read -r repo; do
  if why="$(kogut_held "$repo")"; then
    # shellcheck disable=SC2016 # these are jq's variables
    holds="$(jq -c --arg r "$repo" --arg w "$why" '.[$r] = $w' <<<"$holds")"
  fi
  slugs="$(kogut_fix_worktrees "$repo" | jq -Rsc 'split("\n") | map(select(. != ""))')"
  # shellcheck disable=SC2016 # these are jq's variables
  busy="$(jq -c --arg r "$repo" --argjson s "$slugs" '.[$r] = $s' <<<"$busy")"
done < <(jq -r '.repos[].name' "$tmp/digest.json")

# An update already judged in the same PRs is not reviewed again within
# policy.verdict_days: scripts/verdicts.sh records the verdicts.
verdict_days="$(jq -c '.policy.verdict_days // null' "$KOGUT_CONFIG")"
if [ "$mode" != tasks ] && [ "$verdict_days" != null ]; then kogut_recorded_verdicts; fi >"$tmp/verdicts.json"

# shellcheck disable=SC2016 # these are jq's variables
jq -n --arg mode "$mode" --slurpfile digest "$tmp/digest.json" --argjson holds "$holds" --argjson busy "$busy" \
  --argjson limit "$limit" --slurpfile verdicts "$tmp/verdicts.json" --argjson verdict_days "$verdict_days" \
  '{mode: $mode, repos: $digest[0].repos, shared_updates: ($digest[0].shared_updates // []),
    holds: $holds, busy: $busy, limit: $limit, verdicts: $verdicts, verdict_days: $verdict_days}' |
  jq -f "$KOGUT_ROOT/scripts/agent-plan.jq"
