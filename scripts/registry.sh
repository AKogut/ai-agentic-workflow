#!/usr/bin/env bash
# What a package registry says about one package: its latest version, when each
# recent release came out, whether one is deprecated and where its source
# lives. The model reads this instead of calling curl, so a lookup cannot reach
# any other host: the host is fixed here and the path is built from a name that
# has to look like a package name.
#
#   ./scripts/registry.sh npm <package> [<version>]
#   ./scripts/registry.sh rubygems <gem>
#
# Read-only, needs no token, and prints JSON.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

usage="usage: registry.sh npm <package> [<version>] | registry.sh rubygems <gem>"
[ $# -ge 2 ] || die "$usage"
kind="$1" name="$2" version="${3:-}"

body="$(mktemp)"
trap 'rm -f "$body"' EXIT

# Prints the HTTP status; the body goes to $body. --proto keeps curl on HTTPS
# even if a redirect points elsewhere.
fetch() {
  curl -s --compressed --proto '=https' --max-time 60 -o "$body" -w '%{http_code}' "$1" || echo 000
}

case "$kind" in
  npm)
    [ $# -le 3 ] || die "$usage"
    [ "${#name}" -le 214 ] && [[ "$name" =~ ^(@[a-z0-9][a-z0-9._~-]*/)?[A-Za-z0-9][A-Za-z0-9._~-]*$ ]] ||
      die "not an npm package name: $name"
    [ -z "$version" ] || [[ "$version" =~ ^[0-9A-Za-z][0-9A-Za-z.+-]*$ ]] || die "not a version: $version"
    code="$(fetch "https://registry.npmjs.org/${name/\//%2F}")"
    case "$code" in
      200) ;;
      404) jq -n --arg n "$name" '{name: $n, missing: true}'; exit 0 ;;
      *) die "npm answered HTTP $code for $name" ;;
    esac
    if [ -n "$version" ]; then
      jq --arg v "$version" '{
        name, version: $v, exists: ((.versions // {}) | has($v)),
        published: (.time[$v] // null), deprecated: (.versions[$v].deprecated // null),
        latest: (."dist-tags".latest // null)
      }' "$body"
    else
      jq '{
        name, latest: (."dist-tags".latest // null), dist_tags: (."dist-tags" // {}),
        deprecated: (.versions[."dist-tags".latest // ""].deprecated // null),
        repository: (.repository | if type == "object" then .url else . end),
        recent: ((.time // {}) | del(.created, .modified) | to_entries | sort_by(.value) | reverse | .[:30]
          | map({version: .key, published: .value}))
      }' "$body"
    fi
    ;;
  rubygems)
    [ $# -eq 2 ] || die "$usage"
    [ "${#name}" -le 100 ] && [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "not a gem name: $name"
    code="$(fetch "https://rubygems.org/api/v1/versions/$name.json")"
    case "$code" in
      200) ;;
      404) jq -n --arg n "$name" '{name: $n, missing: true}'; exit 0 ;;
      *) die "RubyGems answered HTTP $code for $name" ;;
    esac
    jq --arg n "$name" '{
      name: $n, latest: (map(select(.prerelease | not)) | .[0].number // null),
      recent: (.[:30] | map({version: .number, published: .created_at, prerelease}))
    }' "$body"
    ;;
  *) die "$usage" ;;
esac
