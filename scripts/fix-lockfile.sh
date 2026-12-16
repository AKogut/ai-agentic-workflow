#!/usr/bin/env bash
# Regenerates a lockfile in a fix's worktree after the model changed a
# manifest: an `overrides` entry for a transitive dependency that Dependabot
# cannot move, or the dependencies of a migration. The package manager writes
# the lockfile and nothing else: no node_modules, no lifecycle scripts, no
# pnpmfile hooks, so no package code runs on this machine.
#
#   ./scripts/fix-lockfile.sh <repo> <slug> [<dir>]
#
# <dir> is the project inside the worktree, its root by default. npm
# (package-lock.json) and pnpm (pnpm-lock.yaml) are supported. pnpm has to be
# the version the repository's packageManager names, and npm has to write the
# lockfile version already there, so the lockfile keeps its format. npm runs
# on the Node the project pins in .nvmrc or .node-version, the newest release
# of it installed here, as the repository's CI runs it: another npm writes
# another lockfile. Without a pin it runs on the Node on PATH, and with a pin
# nothing installed matches, it refuses and names the version to install. The
# script refuses when the fix touches .npmrc or a pnpmfile, which change how
# the package manager runs. Afterwards it lists the versions that changed, the
# releases newly locked that npm published less than cooldown_days ago, which
# the PR will wait for, and, for the critical and high alerts of that project,
# what the lockfile now holds next to the versions that fix them.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

usage="usage: fix-lockfile.sh <repo> <slug> [<dir>]"
[ $# -ge 2 ] && [ $# -le 3 ] || die "$usage"
repo="$1" slug="$2" dir="${3:-.}"
kogut_require_repo "$repo"
[[ "$slug" =~ ^[a-z0-9][a-z0-9-]{1,48}$ ]] || die "not a fix slug: $slug"
worktree="$KOGUT_HOME/.kogut/fixes/$repo/$slug"
[ -d "$worktree" ] || die "there is no fix $repo/$slug: start it with fix-start.sh"
case "$dir" in /* | *..*) die "the project must be a directory inside the worktree: $dir" ;; esac
dir="${dir%/}"
project="$worktree/$dir"
[ -d "$project" ] || die "no directory $dir in the worktree"

# Configuration that changes how the package manager runs is not a fix's to change.
# In a refresh the change is measured from the base that was merged in, whose
# own changes are not the fix's. A file .gitignore names counts too: the package
# manager reads such an .npmrc like any other, and no diff would show it. So does
# any case, because macOS opens .NPMRC as .npmrc.
from=HEAD
[ ! -f "$worktree.pr" ] || from="$(jq -r '.base // "HEAD"' "$worktree.pr")"
# Read in full before the match: grep -q at the end of a pipe can exit before git
# is done writing, and under pipefail git's SIGPIPE would then hide the match and
# let the run go on. A git that fails stops the script instead.
changed="$(kogut_paths "$worktree" diff --name-only --no-renames "$from")"
untracked="$(kogut_paths "$worktree" ls-files --others)"
if LC_ALL=C grep -qiE '(^|/)(\.npmrc|\.pnpmfile\.c?js|\.pnpmfile\.mjs|\.yarnrc(\.yml)?)$' <<<"$changed
$untracked"; then
  die "the fix changes package manager configuration (.npmrc or a pnpmfile); refusing to run it"
fi

if [ -f "$project/pnpm-lock.yaml" ]; then
  manager=pnpm lock=pnpm-lock.yaml
elif [ -f "$project/package-lock.json" ]; then
  manager=npm lock=package-lock.json
else
  die "no package-lock.json or pnpm-lock.yaml in $dir"
fi
[ ! -f "$project/yarn.lock" ] || echo "note: $dir/yarn.lock is left as it is"

# No GitHub token reaches the package manager, and no scripts, audit or notices
# run. node_bin, when set, puts the pinned Node and its npm first on PATH.
node_bin=""
run() {
  (cd "$project" && PATH="${node_bin:+$node_bin:}$PATH" && export PATH &&
    env -u GH_TOKEN -u GITHUB_TOKEN npm_config_ignore_scripts=true npm_config_audit=false \
      npm_config_fund=false npm_config_update_notifier=false "$@")
}

# name → versions in a lockfile, as JSON, for the summary below.
versions() {
  if [ "$manager" = pnpm ]; then
    awk '/^packages:/ { p = 1; next } /^[^ ]/ { p = 0 } p && /^  [^ ]/' "$1" |
      sed -E "s/^  '?(@?[^@']+)@([^:'(]+).*/\1 \2/" |
      jq -R -n '[inputs | split(" ") | {name: .[0], version: .[1]}] | group_by(.name) | map({key: .[0].name, value: (map(.version) | unique)}) | from_entries'
  else
    jq '[.packages | to_entries[] | select(.key != "") | {name: (.key | sub(".*node_modules/"; "")), version: .value.version}]
        | group_by(.name) | map({key: .[0].name, value: (map(.version) | unique)}) | from_entries' "$1"
  fi
}

# The copy keeps the lockfile's name, which tells releases.sh its format.
before_dir="$(mktemp -d)"
trap 'rm -rf "$before_dir"' EXIT
before="$before_dir/$lock"
cp "$project/$lock" "$before"
existing_modules="$(find "$worktree" -name node_modules -type d -prune 2>/dev/null | sort)"

case "$manager" in
  pnpm)
    want="$(jq -r '.packageManager // empty' "$project/package.json" 2>/dev/null)"
    want="${want%%+*}"
    [[ "$want" == pnpm@* ]] || die "$dir/package.json names no pnpm version in packageManager"
    # Asked where the install runs: through corepack, pnpm's version comes from
    # the packageManager nearest the current directory, not from kogut's root.
    have="$(run pnpm --version || true)"
    [ -n "$have" ] || die "no pnpm here; corepack enable pnpm provides the version packageManager names"
    [ "pnpm@$have" = "$want" ] || die "the repository wants $want, but pnpm in $dir is $have"
    run pnpm install --lockfile-only --ignore-scripts --ignore-pnpmfile --reporter=append-only
    ;;
  npm)
    # The npm of the Node the repository pins, as setup-node gives its CI. On
    # 10 Dec 2026 the npm on PATH, 10.9.4 from Node 22, rewrote 132 lines of
    # mobile-task-manager-automation's appium-tests lockfile for a one-package
    # override: it dropped the libc fields npm 11 writes, marked packages dev,
    # and locked again a minimatch an override had lifted past its advisory.
    pin="$(kogut_node_pin "$project" "$worktree")" || die "cannot look for a Node pin above $dir"
    if [ -n "$pin" ]; then
      pin_file="${pin%%$'\t'*}" pin="${pin#*$'\t'}"
      status=0
      node_bin="$(kogut_node_bin "$pin")" || status=$?
      case "$status" in
        0) source_of_node="as $pin_file pins ($pin)" ;;
        2) die "$pin_file pins Node '$pin', which names no version this script can match (26, 26.14 or 26.14.0)" ;;
        *) die "$pin_file pins Node $pin, and no Node installed here matches it; the owner installs it (nvm install $pin), then run this again" ;;
      esac
    else
      source_of_node="from PATH: no .nvmrc or .node-version above $dir"
    fi
    echo "--- npm $(run npm --version) on Node $(run node --version), $source_of_node"
    format="$(jq -r '.lockfileVersion' "$project/package-lock.json")"
    [ "$format" = 3 ] || die "$dir/package-lock.json is lockfile version $format, and npm $(run npm --version) writes 3"
    run npm install --package-lock-only --ignore-scripts --no-audit --no-fund
    ;;
esac

# A lockfile-only run must leave no node_modules behind.
if [ "$(find "$worktree" -name node_modules -type d -prune 2>/dev/null | sort)" != "$existing_modules" ]; then
  find "$worktree" -name node_modules -type d -prune -exec rm -rf {} +
  die "the package manager created node_modules; they were removed, and the lockfile change should not be trusted"
fi

echo "--- $dir/$lock"
git -C "$worktree" diff --stat -- "$dir/$lock" | tail -n 1
echo "--- versions that changed"
jq -r -n --argjson a "$(versions "$before")" --argjson b "$(versions "$project/$lock")" '
  ($a + $b | keys) as $names
  | [$names[] | select($a[.] != $b[.]) | "\(.): \($a[.] // [] | join(", ") | if . == "" then "-" else . end) → \($b[.] // [] | join(", ") | if . == "" then "-" else . end)"]
  | if . == [] then "(none)" else .[] end'

# The releases the lockfile locks now and did not before, dated by npm. Once the
# PR is open it waits until the youngest is cooldown_days old, as kogut_prs[] in
# signals.jq decides, and whatever npm cannot date holds it.
cooldown="$(kogut_policy cooldown_days)"
echo "--- releases newly locked (the PR waits until each is $cooldown days old)"
if dated="$("$KOGUT_ROOT/scripts/releases.sh" new "$before" "$project/$lock" |
  "$KOGUT_ROOT/scripts/releases.sh" published "$cooldown")"; then
  jq -r --argjson days "$cooldown" '
    def clears: .published_at | fromdateiso8601 + $days * 86400 | todate;
    if .count == 0 then "(none)" else
      "\(.count) new; the youngest: \(.youngest | if . then "\(.name) \(.version), published \(.published_at)" else "none dated" end)",
      (.recent[:10][] | "inside the cooldown: \(.name) \(.version), published \(.published_at), clears \(clears)"),
      (if (.recent | length) > 10 then "inside the cooldown: and \((.recent | length) - 10) more" else empty end),
      (.unread[] | "not dated, which holds the PR: \(.)")
    end' <<<"$dated"
else
  echo "(the new releases could not be dated, which holds the PR until they can be)"
fi

# The project's critical and high alerts, from the run's snapshot, against
# what the lockfile holds now. GitHub closes an alert itself once the fix is
# on the default branch; this is a check before that.
state="$KOGUT_HOME/.kogut/state.json"
if [ -f "$state" ]; then
  echo "--- critical and high alerts in $dir (from the last collection)"
  jq -r -n --slurpfile s "$state" --arg r "$repo" --arg dir "$dir" --argjson now "$(versions "$project/$lock")" '
    [$s[0].repos[] | select(.name == $r) | .alerts.items[]?
      | select(.severity | IN("critical", "high"))
      | select((.manifest // "") | (if contains("/") then sub("/[^/]*$"; "") else "." end) == $dir)]
    | group_by(.package)
    | map("\(.[0].package) (\(map(.severity) | unique | join("/"))): now \($now[.[0].package] // [] | join(", ") | if . == "" then "absent" else . end) · fixed in \([.[].patched // empty] | unique | join(" / ") | if . == "" then "no release yet" else . end)")
    | if . == [] then "(none)" else .[] end'
fi
