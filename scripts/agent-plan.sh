#!/usr/bin/env bash
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

usage="usage: agent-plan.sh <sweep|analyze|tasks> [--state | repo ...]"
[ $# -ge 1 ] || die "$usage"
mode="$1"
shift
case "$mode" in sweep | analyze | tasks) ;; *) die "$usage" ;; esac

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
if [ "${1:-}" = --state ]; then
  [ $# -eq 1 ] || die "--state plans from the snapshot collect.sh saved, for the repositories it covered: name none"
  state="$KOGUT_HOME/.kogut/state.json"
  [ -s "$state" ] || die "no snapshot at $state: run ./scripts/collect.sh first"
  jq -e '((if $ENV.KOGUT_NOW then $ENV.KOGUT_NOW | fromdateiso8601 else now end) - (.generated_at | fromdateiso8601)) < 3600' \
    "$state" >/dev/null || die "the snapshot at $state is more than an hour old: run ./scripts/collect.sh again"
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

# shellcheck disable=SC2016 # these are jq's variables
jq -n --arg mode "$mode" --slurpfile digest "$tmp/digest.json" --argjson holds "$holds" --argjson busy "$busy" \
  --argjson limit "$(jq '.policy.parallel_agents // 1' "$KOGUT_CONFIG")" \
  '{mode: $mode, repos: $digest[0].repos, shared_updates: ($digest[0].shared_updates // []),
    holds: $holds, busy: $busy, limit: $limit}' |
  jq -f "$KOGUT_ROOT/scripts/agent-plan.jq"
