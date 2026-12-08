#!/usr/bin/env bash
# Keeps the verdicts of kogut's upgrade reviewers, so that agent-plan.sh starts
# no reviewer for an update it already judged in the same PRs.
#
#   ./scripts/verdicts.sh record <workflow output file>
#
# The file is what the kogut-agents workflow returned: the Workflow tool's whole
# output, or the result in it. Each upgrade review that returned verdicts is
# written to .kogut/verdicts/<key>.json, replacing the record before it for the
# same key: when it was judged, the breaking changes, and per PR its
# fingerprint, verdict, what is affected and why. The fingerprints come from the
# snapshot collect.sh saved, which must be under an hour old, and a PR is
# recorded only when its fingerprint is the one the plan carried, so a PR that
# Dependabot moved during the review is not. Only repositories in
# kogut.config.json are taken. Records older than policy.verdict_days are
# removed. It writes nothing on GitHub.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

usage="usage: verdicts.sh record <workflow output file>"
[ $# -eq 2 ] && [ "$1" = record ] || die "$usage"
output="$2"
[ -f "$output" ] && [ -s "$output" ] || die "no workflow output at $output"
state="$(kogut_fresh_snapshot)"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
jq -c -f "$KOGUT_ROOT/scripts/signals.jq" "$state" >"$tmp/digest.json"
# shellcheck disable=SC2016 # these are jq's variables
jq -c -L "$KOGUT_ROOT/scripts" --slurpfile digest "$tmp/digest.json" \
  --argjson repos "$(jq -c '[.repos[].name]' "$KOGUT_CONFIG")" --arg owner "$(kogut_owner)" \
  'include "verdicts"; record($digest[0]; $repos; $owner; clock)' "$output" >"$tmp/plan.json" 2>/dev/null ||
  die "$output is not the output of the kogut-agents workflow, nor its result"

refused="$(jq -r '.refused // empty' "$tmp/plan.json")"
if [ -n "$refused" ]; then
  echo "the workflow refused its plan, so there is nothing to record: $refused"
  exit 0
fi
unknown="$(jq -r '.unknown // [] | map(tostring) | join(", ")' "$tmp/plan.json")"
[ -z "$unknown" ] || die "not in kogut.config.json: $unknown (known: $(kogut_repos | paste -sd, -)); nothing was recorded"

dir="$(kogut_verdicts_dir)"
mkdir -p "$dir"
jq -r '.notes[]' "$tmp/plan.json"
# A name verdicts.jq built from a key: percent-encoded, so it holds no slash and
# never starts with a dot. Checked again before anything is written.
name_re='^[A-Za-z0-9%_~-][A-Za-z0-9._~%-]*$'
recorded=0
while IFS= read -r item; do
  name="$(jq -r '.name' <<<"$item")"
  [[ "$name" =~ $name_re ]] || die "refusing to write a record named $name"
  # Written beside the store under a hidden name, then moved into place, so a
  # plan never reads half a record.
  part="$(mktemp "$dir/.record.XXXXXX")"
  jq '.record' <<<"$item" >"$part"
  mv -f "$part" "$dir/$name.json"
  jq -r '"recorded \(.record.key): \(.record.prs | length) PR(s)"' <<<"$item"
  recorded=$((recorded + 1))
done < <(jq -c '.write[]' "$tmp/plan.json")
echo "$recorded review(s) recorded in $dir"

days="$(jq -c '.policy.verdict_days // null' "$KOGUT_CONFIG")"
if [ "$days" != null ]; then
  removed=0
  for f in "$dir"/*.json; do
    [ -f "$f" ] || continue
    # shellcheck disable=SC2016 # these are jq's variables
    if jq -e -L "$KOGUT_ROOT/scripts" --argjson days "$days" \
      'include "verdicts"; judged_ts as $at | $at != null and clock - $at > $days * 86400' "$f" >/dev/null 2>&1; then
      rm -f -- "$f"
      removed=$((removed + 1))
    fi
  done
  [ "$removed" -eq 0 ] || echo "removed $removed record(s) judged more than $days days ago"
fi
