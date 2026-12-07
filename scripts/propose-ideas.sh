#!/usr/bin/env bash
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

usage="usage: propose-ideas.sh <repo> [--dry-run]"
[ $# -ge 1 ] && [ $# -le 2 ] || die "$usage"
repo="$1" dry_run=false
kogut_require_repo "$repo"
kogut_require_not_held "$repo"
case "${2:-}" in
  "") ;;
  --dry-run) dry_run=true ;;
  *) die "$usage" ;;
esac
kogut_feature_enabled "$repo" ||
  die "$repo takes no ideas: an idea becomes work only through the feature lane, and policy.feature.repos does not name it"
policy="$(jq -c '.policy.ideas // null' "$KOGUT_CONFIG")"
[ "$(jq -r 'type' <<<"$policy")" = object ] || die "policy.ideas is not set, so kogut proposes no ideas"
full="$(kogut_owner)/$repo"
ideas="$KOGUT_HOME/.kogut/outbox/ideas/$repo.json"
[ -s "$ideas" ] || die "no ideas to propose: $ideas"
jq -e 'type == "array"' "$ideas" >/dev/null 2>&1 || die "the ideas must be a JSON list: $ideas"

kogut_read_env "$repo"
existing="$(gh api --paginate \
  "repos/$full/issues?state=all&labels=kogut-idea&creator=$(jq -rn --arg b "$(kogut_app_bot)" '$b | @uri')&per_page=100" \
  --jq '.[] | select(.pull_request == null) | {number, state, body: (.body // ""), author: {login: .user.login}}' | jq -s .)"
plan="$(jq --argjson existing "$existing" --argjson policy "$policy" --arg app "$(kogut_app_slug)" \
  -f "$KOGUT_ROOT/scripts/ideas-out.jq" "$ideas")"
jq -r '.post[] | "\(.title)\n\n\(.body)\n"' <<<"$plan" | kogut_scan || die "gitleaks flagged an idea; nothing was sent"

skipped() { jq -r '.skipped[] | "skipped \(.key // "an entry"): \(.why)"' <<<"$plan"; }
count="$(jq '.post | length' <<<"$plan")"
if [ "$dry_run" = true ]; then
  jq -r --arg full "$full" --arg bot "$(kogut_app_bot)" \
    '"\(.post | length) idea(s) for https://github.com/\($full), as \($bot): \(.open) open, room for \(.room)",
     (.post[] | "--- \(.title)\n\(.body)")' <<<"$plan"
  skipped
  echo "not sent: --dry-run"
  exit 0
fi
if [ "$count" -eq 0 ]; then
  skipped
  echo "nothing proposed for $repo"
  exit 0
fi

token="$(kogut_app_token "$repo" '{"issues":"write"}')"
[ -n "$token" ] || die "no token from the kogut App for $repo"
(
  export GH_TOKEN="$token"
  kogut_ensure_label "$full" kogut-idea c5def5 "An idea kogut proposed; only the owner's kogut-feature label asks for it"
)
while IFS= read -r idea; do
  created="$(jq '{title, body, labels: ["kogut-idea"]}' <<<"$idea" |
    GH_TOKEN="$token" gh api -X POST "repos/$full/issues" --input - --jq '"#\(.number) \(.html_url)"')"
  echo "proposed $created: $(jq -r '.title' <<<"$idea")"
  # shellcheck disable=SC2016 # $k belongs to jq
  jq --arg k "$(jq -r '.key' <<<"$idea")" 'map(select(type != "object" or .key != $k))' "$ideas" >"$ideas.tmp" && mv "$ideas.tmp" "$ideas"
done < <(jq -c '.post[]' <<<"$plan")
skipped
mkdir -p "$KOGUT_HOME/.kogut/sent"
mv "$ideas" "$KOGUT_HOME/.kogut/sent/$(date +%Y%m%d-%H%M%S)-ideas-$repo.json"
