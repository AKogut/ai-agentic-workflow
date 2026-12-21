#!/usr/bin/env bash
# Runs the policy in scripts/signals.jq against a fixed snapshot and checks
# each rule. KOGUT_NOW pins the clock, so the ages in the fixture never drift.
#
#   ./tests/run.sh
# The single-quoted strings are jq programs, and their $variables belong to jq.
# shellcheck disable=SC2016
set -euo pipefail
cd "$(dirname "$0")/.."

signals="$(KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq tests/fixtures/state.json)"
helpers='
  def repo($n): .repos[] | select(.name == $n);
  def pr($r; $n): repo($r) | (.dependabot_prs + .other_prs)[] | select(.number == $n);
  def pr_k($r; $n): repo($r) | .kogut_prs[] | select(.number == $n);
  def task($r; $n): repo($r) | .tasks[] | select(.number == $n);
'

passed=0
failed=0
# check <name> <jq program> [input]; the input defaults to the signals digest.
check() {
  if jq -e "$helpers $2" <<<"${3:-$signals}" >/dev/null; then
    echo "ok    $1"
    passed=$((passed + 1))
  else
    echo "FAIL  $1"
    failed=$((failed + 1))
  fi
}

echo "merge gate"
check "a green patch past the cooldown is ready to merge" \
  'pr("alpha"; 1) | .ready_to_merge and .blockers == []'
check "a PR younger than the cooldown is held back" \
  'pr("alpha"; 2) | (.ready_to_merge | not) and .blockers == ["younger than the 3-day cooldown"]'
check "a branch run waits for the cooldown, unless the PR fixes a high alert" \
  '[pr("alpha"; 1), pr("alpha"; 2), pr("delta"; 19), pr("delta"; 21) | .in_cooldown] == [false, true, false, true]'
check "a Dependabot PR names its branch, for a run on it" \
  'pr("alpha"; 2) | .branch == "dependabot/npm_and_yarn/opentelemetry/core-3.0.0"'
check "red checks block the merge" \
  'pr("alpha"; 3) | .checks == "red" and .blockers == ["checks are red"]'
check "a required check that never ran blocks a green PR" \
  'pr("alpha"; 4) | .checks == "green" and .blockers == ["required check '"'ci'"' did not run"]'
check "a check still running leaves the PR pending" \
  'pr("alpha"; 6) | .checks == "pending" and (.ready_to_merge | not)'
check "without required checks nothing is ever ready" \
  'pr("beta"; 7) | .checks == "green" and .blockers == ["no required checks on the default branch"]'
check "a green PR behind the default branch is held back" \
  'pr("delta"; 18) | .checks == "green" and (.ready_to_merge | not) and .blockers
     == ["behind the default branch: the ruleset wants it up to date, and Dependabot rebases only on conflicts"]'

echo
echo "security fixes and the cooldown"
check "a young PR that fixes a high alert skips the cooldown" \
  'pr("delta"; 19) | .age_days < 3 and .ready_to_merge and .blockers == []
     and .directory == "/app/gateway" and .fixes == [{package: "undici", severity: "high", count: 1, alerts: [2]}]'
check "an alert in another directory is not fixed by the PR" \
  'pr("delta"; 20) | .directory == "/" and .fixes == [] and .blockers == ["younger than the 3-day cooldown"]'
check "a fix for a medium alert still waits, and versions compare by number" \
  'pr("delta"; 21) | .fixes == [{package: "qs", severity: "medium", count: 1, alerts: [3]}]
     and .blockers == ["younger than the 3-day cooldown"]'
check "each update is matched against the alerts on its own version line" \
  'pr("delta"; 22) | .fixes == [{package: "brace-expansion", severity: "high", count: 2, alerts: [4, 5]}] and .ready_to_merge'
check "a pre-release still inside the range, or an alert without a range, fixes nothing" \
  '[pr("delta"; 23, 25) | .fixes == [] and .blockers == ["younger than the 3-day cooldown"]] == [true, true]'
check "a group names its one directory in the body, and across several it has none" \
  '[pr("delta"; 26, 24) | .directory] == ["/app", null]
     and (pr("delta"; 26) | .ready_to_merge) and (pr("delta"; 24) | .fixes == [] and (.ready_to_merge | not))'
check "a group's fixes are read from its table, past the quoted blocks" \
  'pr("delta"; 26) | .fixes == [{package: "ms", severity: "high", count: 1, alerts: [9]}]'
check "an update claimed in quoted release notes fixes nothing" \
  'pr("delta"; 27) | (.updates | map(.package)) == ["tar"] and .fixes == []
     and .blockers == ["younger than the 3-day cooldown"]'
check "without cooldown_skip_severity every PR waits the cooldown" \
  'pr("delta"; 19) | .fixes != [] and .blockers == ["younger than the 3-day cooldown"]' \
  "$(jq '.policy |= del(.cooldown_skip_severity)' tests/fixtures/state.json |
    KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq)"

# The cooldown from what a PR carries. Each argument is one PR of delta from #80,
# as a jq object to add to a green one, with the days since it was opened, since
# its head commit and since npm published each release it newly locks. `undated`
# is one of which nothing could be dated, and `fix` a group whose undici fixes a
# high alert.
aged() {
  local o prs=""
  for o in "$@"; do
    prs="$prs$(jq -cn 'def ago($d): 1793361600 - $d * 86400 | todate;
      def opened($created; $head): {createdAt: ago($created), head_committed_at: ago($head)};
      def locks($days; $unread): [$days | to_entries[] | {name: .key, version: "1.0.1", published_at: ago(.value)}]
        | {new_releases: {lockfiles: ["package-lock.json"], count: length, youngest: max_by(.published_at),
            recent: [.[] | select(.published_at > ago(3))], unread: $unread}};
      def undated: {new_releases: {lockfiles: [], count: 0, youngest: null, recent: [], unread: ["no npm release"]}};
      def fix: {title: "chore(deps): bump the app group in /app/gateway with 2 updates",
        body: "Updates `undici` from 7.1.0 to 7.1.2\nUpdates `left-pad` from 1.3.0 to 1.3.1"}; '"$o")
"
  done
  jq --argjson prs "$(jq -cs . <<<"$prs")" '(.repos[] | select(.name == "delta") | .prs) |= (
      (.[] | select(.number == 19)) as $base
      | [$prs | to_entries[] | $base + {number: (80 + .key), title: "chore(deps-dev): bump a from 1.0.0 to 1.0.1", body: ""} + .value])' \
    tests/fixtures/state.json | KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq
}
waits='def waits: .repos[] | select(.name == "delta") | .dependabot_prs | map([.in_cooldown, .cooldown_ends, .blockers]);
  def why($n): pr("delta"; $n).auto_merge.why[] | select(contains("this tier waits"));'
cd_moved="$(aged 'opened(16; 2) + locks({a: 1, b: 40}; [])' 'opened(16; 0) + locks({a: 9, b: 40}; [])')"
check "a PR taken to a newer release in place waits from that release, not from the day it was opened" \
  "$waits"' waits[0] == [true, "2026-11-01T12:00:00Z", ["younger than the 3-day cooldown: a 1.0.1 came out on 2026-10-29"]]
     and pr("delta"; 80).cooldown.basis == "release"
     and ([why(80)] == ["a 1.0.1 came out on 2026-10-29, and this tier waits the full 3-day cooldown"])' "$cd_moved"
check "a rebase that changes no version does not restart the clock where the releases are dated" \
  "$waits"' waits[1] == [false, null, []] and pr("delta"; 81).cooldown.since == "2026-10-21T12:00:00Z" and [why(81)] == []' "$cd_moved"
cd_undated="$(aged 'opened(16; 1) + undated' 'opened(5; 5.01) + undated' 'opened(16; 1) + locks({a: 9}; ["b is not on the npm registry"])' \
  'opened(16; 2) + locks({a: 1}; ["b is not on the npm registry"])' 'opened(16; 1) + undated + {head_committed_at: null, timeline_unread: true}')"
check "what cannot be dated waits from the PR's head when that is younger than the PR" \
  "$waits"' [waits[0, 2]] == [range(2) | [true, "2026-11-01T12:00:00Z",
       ["younger than the 3-day cooldown: not all it carries could be dated, and its head is from 2026-10-29"]]]
     and waits[1] == [false, null, []] and [why(80)] == ["not all it carries could be dated, and its head is from 2026-10-29, and this tier waits the full 3-day cooldown"]' "$cd_undated"
check "and from a release that is younger still, where one was dated" \
  "$waits"' waits[3][1] == "2026-11-01T12:00:00Z" and pr("delta"; 83).cooldown.basis == "release"' "$cd_undated"
check "with no date for the head either it is held, with no end named" \
  "$waits"' waits[4] == [true, null, ["younger than the 3-day cooldown: neither what it carries nor its head could be dated"]]
     and [why(84)] == ["neither what it carries nor its head could be dated, and this tier waits the full 3-day cooldown"]' "$cd_undated"
check "a PR opened today waits its three days however old its releases are" \
  "$waits"' waits == [[true, "2026-11-01T12:00:00Z", ["younger than the 3-day cooldown"]]] and [why(80)] == ["1 day old, and this tier waits the full 3-day cooldown"]' \
  "$(aged 'opened(1; 1) + locks({a: 40}; [])')"
cd_fix="$(aged 'opened(1; 1) + fix + locks({undici: 0.5, "left-pad": 2}; [])' 'opened(1; 1) + fix + locks({undici: 0.5, "left-pad": 9}; [])' \
  'opened(1; 1) + fix + undated' 'opened(1; 1) + locks({undici: 0.5, c: 2}; []) + {title: "chore(deps): bump undici from 7.1.0 to 7.1.2 in /app/gateway"}')"
check "a fix for a high alert lifts the cooldown for its package, and the rest of the group still waits" \
  "$waits"' waits[0] == [true, "2026-10-31T12:00:00Z", ["younger than the 3-day cooldown: left-pad 1.0.1 came out on 2026-10-28"]]
     and pr("delta"; 80).cooldown.lifted == ["undici"]' "$cd_fix"
check "a group whose other releases are old enough brings the fix at once, however young the PR is" \
  "$waits"' waits[1] == [false, null, []] and pr("delta"; 81).ready_to_merge' "$cd_fix"
check "and waits as any PR does when they cannot be dated" \
  "$waits"' waits[2] == [true, "2026-11-01T12:00:00Z", ["younger than the 3-day cooldown"]]' "$cd_fix"
check "a PR that carries the fix alone skips the cooldown, with whatever it locks besides" \
  "$waits"' waits[3] == [false, null, []]' "$cd_fix"
check "the unattended tier waits for the fix's own release too" \
  "$waits"' [why(81, 83)] == [range(2) | "undici 1.0.1 came out on 2026-10-30, and this tier waits the full 3-day cooldown"]' "$cd_fix"
check "the digest counts such PRs as in cooldown, and the summary names the real end, or says there is none" \
  '(.digest[] | select(.name == "delta") | .text | contains("**In cooldown:** 4 PRs"))
     and (.summary.text | contains("- delta [#80](https://github.com/example/delta/pull/19): free from 2026-11-01 12:00 UTC\n")
       and contains("- delta [#84](https://github.com/example/delta/pull/19): held until what it carries can be dated"))' \
  "$(jq -cn --argjson digest "$(jq -c -f scripts/digest.jq <<<"$cd_undated")" --argjson summary "$(jq -c --argjson reports '[]' -f scripts/summary.jq <<<"$cd_undated")" '{$digest, $summary}')"

echo
echo "commands to Dependabot"
check "a PR behind the default branch asks for a rebase" \
  'pr("epsilon"; 60) | .command == {name: "rebase", reason: "behind the default branch"}'
check "a conflict asks for a rebase once Dependabot has had a day to rebase" \
  '[pr("epsilon"; 61, 62) | .command.name] == ["rebase", null]'
check "a PR someone else edited asks to be recreated" \
  'pr("epsilon"; 63) | .command.name == "recreate" and (.dependabot_note.text | startswith("Looks like this PR has been edited"))'
check "when Dependabot says it cannot update, no command repeats it" \
  'pr("epsilon"; 64) | .command == null and (.dependabot_note.text | startswith("Dependabot cannot update"))'
check "a command goes out once per head, and comments before the head are history" \
  '(pr("epsilon"; 65) | .command == null and .asked == {command: "rebase", at: "2026-10-28T12:00:00Z"})
   and (pr("epsilon"; 66) | .command.name == "rebase" and .asked == null and .dependabot_note == null)'
check "a red PR asks for a rebase only when the base has moved since it failed" \
  '[pr("epsilon"; 67, 68) | .command.name] == ["rebase", null]'
check "a red PR that no command would move names its failed runs for a retry" \
  'pr("alpha"; 3) | .command == null and .retry.runs == [103]'
check "a rebase, or a failed check that is no Actions run, leaves nothing to retry" \
  '[pr("epsilon"; 67, 68) | .retry] == [null, null]'
check "a green PR has nothing to retry" \
  'pr("alpha"; 1) | .retry == null'
check "a red kogut PR that needs fix-ci names its failed runs for a retry" \
  'pr_k("alpha"; 30) | .needs == "fix-ci" and .retry.runs == [130]'
check "a kogut PR past its limit, or a green one, has nothing to retry" \
  '[pr_k("alpha"; 32, 31, 33) | .retry] == [null, null, null]'
check "a stranger cannot speak for Dependabot or for kogut" \
  'pr("epsilon"; 69) | .command.name == "rebase" and .dependabot_note == null and .asked == null'
check "Dependabot refusing the App is neither an answer about the PR nor a command that counts" \
  'pr("epsilon"; 70) | .command.name == "rebase" and .dependabot_note == null and .asked == null'
check "a PR whose head commit and comments could not be read gets no command and no retry, and says so" \
  '[pr("epsilon"; 60, 61, 63), pr("alpha"; 3) | {command, retry, timeline_unread}]
     == [range(4) | {command: null, retry: null, timeline_unread: true}]' \
  "$(jq '(.repos[] | select(.name == "epsilon") | .prs[] | select(.number | IN(60, 61, 63))) += {timeline_unread: true}
    | (.repos[] | select(.name == "alpha") | .prs[] | select(.number == 3)) += {timeline_unread: true}' tests/fixtures/state.json |
    KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq)"
check "a PR whose timeline was read, or a snapshot from before the flag, is judged as before" \
  '[pr("epsilon"; 60), pr("alpha"; 3) | .timeline_unread] == [false, false]'

echo
echo "retries on a PR: Pages and workflow files"
# Each red PR fails in one or two workflows of the repository "pages": CI (read
# whole), Report (deploys to Pages), Docs (its latest run on main failed on a
# Pages deploy), Nightly (file unread), CodeQL (GitHub's own), two named Lint,
# Smoke (no file on main) and Old (disabled). #20 to #23 are kogut's.
pr_retry="$(KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq tests/fixtures/pr-retry.json)"
pr_retry_of() { # a jq filter over the fixture; the digest of the result
  jq "$1" tests/fixtures/pr-retry.json | KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq
}
check "a run of a workflow read whole that does not deploy to Pages is still retried, once per run" \
  '[pr("pages"; 1), pr_k("pages"; 20) | {runs: .retry.runs, retry_held}] == [{runs: [101], retry_held: []}, {runs: [120], retry_held: []}]' \
  "$pr_retry"
check "a run of a workflow that deploys to Pages is not retried, and says why" \
  '[pr("pages"; 2), pr_k("pages"; 21) | .retry == null and .retry_held == [{run: (.number + 100), workflow: "Report",
     path: ".github/workflows/report.yml", reason: "it deploys to Pages, so a retry would run its Pages jobs again and add a second artifact of the same name"}]]
     == [true, true]' \
  "$pr_retry"
check "a run whose workflow last failed on main on a Pages deploy is not retried, though its file shows none" \
  '[pr("pages"; 3), pr_k("pages"; 23) | .retry == null and (.retry_held | length == 1 and (.[0] | .workflow == "Docs"
     and (.reason | startswith("its latest run on the default branch failed on a Pages deploy (pages-artifact-missing)"))))]
     == [true, true]' \
  "$pr_retry"
check "a run whose workflow file could not be read is not retried, and says why" \
  'pr("pages"; 4) | .retry == null and .retry_held == [{run: 104, workflow: "Nightly", path: ".github/workflows/nightly.yml",
     reason: "its workflow file could not be read on the default branch, so kogut cannot tell whether it deploys to Pages"}]' \
  "$pr_retry"
check "a PR red in two workflows retries the safe run and holds back the other" \
  '[pr("pages"; 5), pr_k("pages"; 22) | {runs: .retry.runs, held: [.retry_held[] | {run, workflow}]}]
     == [{runs: [105], held: [{run: 106, workflow: "Report"}]}, {runs: [122], held: [{run: 123, workflow: "Nightly"}]}]' \
  "$pr_retry"
check "a run kogut cannot place on one workflow is not retried: two of the name, none of it, or no name" \
  '[pr("pages"; 7, 9, 10) | .retry == null and (.retry_held[0] | .path == null)] == [true, true, true]
     and ([pr("pages"; 7, 9, 10) | .retry_held[0].reason]
       == ["2 workflows are named Lint, so kogut cannot tell which one ran it",
           "no workflow of the repository is named Preview, so kogut cannot tell whether a retry would deploy to Pages again",
           "kogut cannot tell which workflow ran it, so not whether a retry would deploy to Pages again"])' \
  "$pr_retry"
check "GitHub's own workflow, a file not on main and a disabled workflow are not retried either" \
  '[pr("pages"; 6, 8, 11) | .retry == null and (.retry_held | length == 1)] == [true, true, true]
     and ([pr("pages"; 6, 8, 11) | .retry_held[0].reason | split(",")[0]]
       == ["it is one of GitHub'"'"'s own workflows", "its workflow file is not on the default branch", "its workflow is not active"])' \
  "$pr_retry"
check "a PR a command would move has no retry, and holds nothing back either" \
  'pr("pages"; 12) | .command.name == "rebase" and .retry == null and .retry_held == []' \
  "$pr_retry"
check "a snapshot from before pages and file names every failed run, as before" \
  '[(.repos[0].dependabot_prs + .repos[0].kogut_prs)[] | select(.number != 12) | {number, runs: .retry.runs, held: .retry_held}]
     == ([[1, [101]], [2, [102]], [3, [103]], [4, [104]], [5, [105, 106]], [6, [107]], [7, [108]], [8, [109]], [9, [110]],
          [10, [111]], [11, [112]], [20, [120]], [21, [121]], [22, [122, 123]], [23, [124]]]
         | map({number: .[0], runs: .[1], held: []}))' \
  "$(pr_retry_of '(.repos[].workflows[]) |= del(.file, .pages, .cause)')"
check "in such a snapshot a failed Pages deploy still holds its workflow back, and the rest is retried as before" \
  '[pr("pages"; 3), pr_k("pages"; 23) | .retry == null and .retry_held[0].workflow == "Docs"] == [true, true]
     and ([pr("pages"; 2, 4, 7, 10) | .retry_held == [] and (.retry.runs | length == 1)] == [true, true, true, true])' \
  "$(pr_retry_of '(.repos[].workflows[]) |= del(.file, .pages)')"
check "a snapshot with pages but without file holds a Pages workflow, and retries a run it cannot place" \
  '(pr("pages"; 2) | .retry == null and (.retry_held[0].reason | startswith("it deploys to Pages")))
     and ([pr("pages"; 4, 7, 9, 10) | .retry_held == []] == [true, true, true, true])' \
  "$(pr_retry_of '(.repos[].workflows[]) |= del(.file)')"

echo
echo "branches to prune"
branches="$(KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq tests/fixtures/branches.json)"
b_helpers='def b: .repos[0].branches; def kept($n): b.kept[] | select(.name == $n);'
b_check() { check "$1" "$b_helpers $2" "$branches"; }
b_check "a branch whose tip is the head of a merged PR can go, and says which" \
  'b.prunable[] | select(.name == "merged") == {name: "merged", tip: "b1", pr: 11, merged_into: "main"}'
b_check "a reused name matches the merged PR with its tip, not an older one" \
  'b.prunable[] | select(.name == "reused") | .pr == 13'
b_check "only those two are prunable" \
  '[b.prunable[].name] == ["merged", "reused"]'
b_check "every branch lands in exactly one list" \
  '(b.prunable | length) + (b.kept | length) == 15 and b.status == "ok"'
b_check "the default branch stays, even at the head of a merged PR" 'kept("main").kind == "default"'
b_check "a protected branch stays" 'kept("protected").kind == "protected"'
b_check "a merge into another branch keeps it: that work may never land" \
  'kept("merged-elsewhere") | .kind == "merged-elsewhere" and (.reason | contains("into feature/stack"))'
b_check "commits after the merge keep a branch" \
  'kept("later-commits") | .kind == "later-commits" and (.reason | contains("#14"))'
b_check "a branch with no PR stays, such as flakemetry docs-snapshots" \
  '(kept("no-pr").kind == "no-pr") and (kept("docs-snapshots").kind == "no-pr")'
b_check "a PR closed without merging keeps its branch" 'kept("closed").kind == "not-merged"'
b_check "an open PR with it as head keeps a merged branch, from either list" \
  '(kept("open-head").reason == "head of open PR #2") and (kept("open-head-unlisted").reason == "head of open PR #19")'
b_check "an open PR with it as base keeps a merged branch" 'kept("open-base").reason == "base of open PR #3"'
b_check "a merge from a fork does not count" 'kept("fork-merged").kind != null and ([b.prunable[].name] | index("fork-merged") == null)'
b_check "a branch without a readable tip stays" 'kept("no-tip").kind != null'
b_check "an open Dependabot branch stays" 'kept("dependabot/npm_and_yarn/x-1.0.1").reason == "head of open PR #1"'
over_limit="$(jq '.repos[0].prs += [range(0; 100) | {number: (1000 + .), title: "x", author: {login: "example"}, isDraft: false, createdAt: "2026-10-20T12:00:00Z", statusCheckRollup: [], headRefName: "h\(.)", baseRefName: "main"}]' tests/fixtures/branches.json |
  KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq)"
check "over 100 open PRs, nothing is prunable" \
  '.repos[0].branches | .prunable == [] and (.kept[] | select(.name == "merged") | .kind == "unread")' "$over_limit"
check "branches that could not be read leave nothing prunable" \
  '.repos[0].branches == {status: "unavailable", prunable: [], kept: []}' \
  "$(jq '.repos[0].branches = {status: "unavailable", items: []}' tests/fixtures/branches.json | KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq)"
check "a snapshot without branches leaves nothing prunable" \
  '.repos[0].branches == {status: "unavailable", prunable: [], kept: []}' \
  "$(jq 'del(.repos[0].branches)' tests/fixtures/branches.json | KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq)"
b_digest="$(jq -c -f scripts/digest.jq <<<"$branches")"
check "the digest counts prunable branches" \
  '.[0].text | contains("**Merged branches to prune:** 2")' "$b_digest"
quiet_with_branches="$(jq -cn '{repos: [{name: "r", url: "https://example/r", ci_failing: [], dependabot_prs: [], kogut_prs: [], tasks: [], other_prs: [], workflows_disabled: [], hygiene_issues: [], branches: {status: "ok", prunable: [{name: "x"}], kept: []}}]}' | jq -c -f scripts/digest.jq)"
check "prunable branches do not change the colour or ask for anything" \
  '.[0] | .status == "green" and (.text | contains("Nothing needs you.") and contains("**Merged branches to prune:** 1"))' "$quiet_with_branches"

echo
echo "version bumps"
check "patch, minor and major are read from the title" \
  '[pr("alpha"; 1, 4, 2) | .bump.semver] == ["patch", "minor", "major"]'
check "a group PR carries no single version" \
  'pr("alpha"; 3) | .bump == null'
check "a capitalised Bump with a directory suffix is read" \
  'pr("delta"; 15) | .bump == {package: "body-parser", from: "2.3.0", to: "2.4.0", semver: "minor"}'
check "below 1.0 the first non-zero part is the major" \
  '[pr("delta"; 14) | .semver] + [pr("delta"; 12) | .updates[0].semver] == ["major", "major"]'
check "a patch below 1.0 stays a patch" \
  'pr("delta"; 13) | .updates[0] | .semver == "patch" and .package == "tsdown"'
check "a group PR lists the updates from its body, not from quoted release notes" \
  'pr("delta"; 12) | .updates | map(.package)
     == ["@opentelemetry/exporter-trace-otlp-http", "next", "typescript-eslint"]'
check "an update named only in a group's table still counts" \
  'pr("delta"; 26) | (.updates | map(.package)) == ["left-pad", "ms", "sharp"] and .semver == "major"'
check "a group PR is rated by its riskiest update" \
  '[pr("delta"; 12, 13) | .semver] == ["major", "patch"]'
check "a title without versions falls back to the body" \
  'pr("delta"; 16) | .bump == null and .semver == "patch" and .ready_to_merge'
check "a PR whose versions cannot be read is never ready" \
  'pr("delta"; 17) | .semver == null and .blockers == ["no versions in the title or the body"]'

# Digests: PR 17 again, past the cooldown and green, under titles and bodies
# Dependabot writes for an image moved to a new digest of the same tag.
digest_prs="$(jq '
  def badge($pm; $from; $to): "[![Dependabot compatibility score](https://dependabot-badges.githubapp.com/badges/compatibility_score?dependency-name=node&package-manager=\($pm)&previous-version=\($from)&new-version=\($to))](https://docs.github.com/x)";
  (.repos[] | select(.name == "delta") | .prs) as $prs
  | ($prs[] | select(.number == 17)) as $base
  | (.repos[] | select(.name == "delta") | .prs) += [
      $base + {number: 40, title: "chore(deps): bump node from `6bd9ab4` to `454d0b0`",
        body: "Bumps node from `6bd9ab4` to `454d0b0`.\n\n\n\(badge("docker"; "26-alpine"; "26-alpine"))\n"},
      $base + {number: 41, title: "ci(deps): bump example/action from `1a2b3c4` to `5d6e7f8`",
        body: "Bumps [example/action](https://github.com/example/action) from `1a2b3c4` to `5d6e7f8`.\n\(badge("github_actions"; "1a2b3c4"; "5d6e7f8"))\n"},
      $base + {number: 42, title: "chore(deps): bump node from `6bd9ab4` to `454d0b0` in /docker",
        body: "Bumps node from `6bd9ab4` to `454d0b0`.\n\(badge("docker"; "26-alpine"; "27-alpine"))\n"},
      $base + {number: 43, title: "chore(deps): bump node from `6bd9ab4` to `454d0b0`",
        body: "Bumps node from `6bd9ab4` to `454d0b0`.\n<details>\n\(badge("docker"; "26-alpine"; "26-alpine"))\n</details>\n"}
    ]' tests/fixtures/state.json | KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq)"
check "an image moved to a new digest of the same tag ranks as digest, and is ready" \
  'pr("delta"; 40) | .semver == "digest" and .bump == null and .blockers == [] and .ready_to_merge
     and .digest == {package: "node", from: "6bd9ab4", to: "454d0b0", tag: "26-alpine"}' "$digest_prs"
check "a digest update stays out of the unattended tier" \
  'pr("delta"; 40) | .auto_merge.eligible | not' "$digest_prs"
check "an action taken from one commit to another stays unread" \
  'pr("delta"; 41) | .semver == null and .digest == null and .blockers == ["no versions in the title or the body"]' "$digest_prs"
check "a digest bump whose tag changed is no digest update" \
  'pr("delta"; 42) | .semver == null and .digest == null and (.ready_to_merge | not)' "$digest_prs"
check "a badge quoted below the text Dependabot writes is not read" \
  'pr("delta"; 43) | .semver == null and .digest == null and (.ready_to_merge | not)' "$digest_prs"

# Groups: PR 17 once more, under rows Dependabot writes for an action taken from
# one commit to another, and titles that count more updates than the body lists.
group_prs="$(jq '
  def sha($c): $c * 40;
  (.repos[] | select(.name == "delta") | .prs) as $prs
  | ($prs[] | select(.number == 17)) as $base
  | (.repos[] | select(.name == "delta") | .prs) += [
      $base + {number: 44, title: "ci(deps): bump the actions group with 2 updates",
        body: "Updates `actions/checkout` from 7.0.1 to 7.0.2\nUpdates `example/gate` from `\(sha("e"))` to `\(sha("9"))`"},
      $base + {number: 45, title: "ci(deps): bump the actions group with 2 updates",
        body: "Updates `actions/checkout` from 7.0.1 to 7.0.2\nUpdates `example/gate` from 4\(sha("e")[1:]) to 9\(sha("a")[1:])"},
      $base + {number: 46, title: "chore(deps): bump the tools group with 3 updates",
        body: "Updates `a` from 1.0.0 to 1.0.1\nUpdates `b` from 1.0.0 to 1.0.1"},
      $base + {number: 47, title: "chore(deps): bump the images group across 3 directories with 1 update",
        body: "Updates `node` from 26.14.0-slim to 26.15.0-slim\nUpdates `node` from 26.14.0-slim to 26.15.0-slim\nUpdates `node` from 26.13.0-slim to 26.15.0-slim"},
      $base + {number: 48, title: "ci(deps): bump the actions group with 1 update",
        body: "Updates `example/gate` from 4\(sha("e")[1:]) to 9\(sha("a")[1:])"},
      $base + {number: 49, title: "chore(deps): bump the tools group in /app with 2 updates",
        body: "| Package | From | To |\n| --- | --- | --- |\n| [a](https://x) | `1.0.0` | `1.0.1` |\n| [b](https://x) | `1.0.0` | `1.0.1` |\n"}
    ]' tests/fixtures/state.json | KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq)"
check "a group with an action taken from one commit to another is not rated by its other rows alone" \
  '[pr("delta"; 44, 45) | [.ready_to_merge, .semver, .blockers]]
     == [range(2) | [false, "patch", ["the versions of 1 of the group'"'"'s 2 updates could not be read"]]]' "$group_prs"
check "nor is one whose body lists fewer updates than its title counts" \
  'pr("delta"; 46) | .blockers == ["the versions of 1 of the group'"'"'s 3 updates could not be read"]' "$group_prs"
check "a group read whole is ready, from its table too, and a package in several directories counts once" \
  '[pr("delta"; 47, 49) | [.ready_to_merge, .blockers]] == [[true, []], [true, []]]' "$group_prs"
check "a commit that starts with a digit is no version, so a group of them has none to read" \
  'pr("delta"; 48) | .semver == null and .updates == [] and .blockers == ["no versions in the title or the body"]' "$group_prs"

echo
echo "majors split across PRs"
check "PRs that take one npm scope to a new major point at each other" \
  '[pr("delta"; 11, 12) | .belongs_with] == [[12], [11]]'
check "neither part of a split major is ready on its own" \
  'pr("delta"; 11) | (.ready_to_merge | not)
     and .blockers == ["major split across PRs: take it together with #12"]'
check "a lone major and green patches are not held back" \
  '[pr("delta"; 13, 14) | .belongs_with == [] and .ready_to_merge] == [true, true]'
# Majors of PR 14, green and past the cooldown, under the titles of one npm scope
# in two directories, of @types packages, and of a group across two directories.
majors_of() { # titles, one per PR from #50; the digest of delta with those PRs alone
  jq --argjson titles "$(jq -cn '$ARGS.positional' --args "$@")" '(.repos[] | select(.name == "delta") | .prs) |= (
      (.[] | select(.number == 14)) as $base
      | [$titles | to_entries[] | $base + {number: (50 + .key), title: .value, body: (if .value | test("group") then
          "Updates `@otel/core` from 2.1.0 to 3.0.0" else "" end)}])' tests/fixtures/state.json |
    KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq
}
check "one scope taken to a new major in two directories is two upgrades, each whole in its own lockfile" \
  '[pr("delta"; 50, 51) | [.directory, .semver, .belongs_with, .ready_to_merge]]
     == [["/app", "major", [], true], ["/web", "major", [], true]]' \
  "$(majors_of 'chore(deps): bump @otel/core from 2.1.0 to 3.0.0 in /app' 'chore(deps): bump @otel/sdk from 2.1.0 to 3.0.0 in /web')"
check "in one directory it is still one, and a group across several may be the other half" \
  '[pr("delta"; 50, 51, 52) | .belongs_with] == [[51, 52], [50, 52], [50, 51]]' \
  "$(majors_of 'chore(deps): bump @otel/api from 2.1.0 to 3.0.0 in /app' 'chore(deps): bump @otel/sdk from 2.1.0 to 3.0.0 in /app' \
    'chore(deps): bump the otel group across 2 directories with 1 update')"
check "majors of two @types packages are two upgrades too" \
  '[pr("delta"; 50, 51) | [.semver, .belongs_with, .ready_to_merge]] == [["major", [], true], ["major", [], true]]' \
  "$(majors_of 'chore(deps-dev): bump @types/node from 25.1.0 to 26.0.0' 'chore(deps-dev): bump @types/jest from 29.5.0 to 30.0.0')"

echo
echo "one release split across PRs"
ls_fixture=tests/fixtures/lockstep.json
ls_signals="$(KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq "$ls_fixture")"
ls_check() { check "$1" "$2" "$ls_signals"; }
ls_check "vitest in one group and @vitest/coverage-v8 in another block both, each naming the other (flakemetry #588 and #590)" \
  '[pr("one"; 588, 590) | [.moves_with, .ready_to_merge, .blockers]]
   == [[[590], false, ["lockstep update split across PRs (@vitest/coverage-v8 and vitest to 5.1.2): take it together with #590"]],
       [[588], false, ["lockstep update split across PRs (@vitest/coverage-v8 and vitest to 5.1.2): take it together with #588"]]]'
ls_check "one npm scope taken to one version in two PRs blocks both" \
  '[pr("one"; 10, 11) | [.moves_with, .ready_to_merge]] == [[[11], false], [[10], false]]
   and pr("one"; 10).blockers
     == ["lockstep update split across PRs (@typescript-eslint/eslint-plugin and @typescript-eslint/parser to 8.50.1): take it together with #11"]'
ls_check "one group that carries both halves is whole" \
  'pr("one"; 12) | .moves_with == [] and .ready_to_merge'
ls_check "one family taken to different versions is two releases, not a split" \
  '[pr("one"; 13, 14) | .moves_with == [] and .ready_to_merge] == [true, true]'
ls_check "@types/* packages are versioned on their own, so one version ties nothing" \
  '[pr("one"; 15, 16) | .moves_with == [] and .ready_to_merge] == [true, true]'
ls_check "a major split keeps its one blocker and gets no second one of the same meaning" \
  '[pr("one"; 17, 18) | [.belongs_with, .moves_with, .blockers]]
   == [[[18], [], ["major split across PRs: take it together with #18"]], [[17], [], ["major split across PRs: take it together with #17"]]]'
ls_check "a PR in another directory updates another lockfile, so it splits nothing" \
  '[pr("one"; 19, 20) | [.directory, .moves_with, .ready_to_merge]] == [["/app", [], true], ["/", [], true]]'
ls_check "a group across several directories names none, so it may be the other half in any of them" \
  '[pr("one"; 21, 22) | [.directory, .moves_with]] == [["/web", [22]], [null, [21]]]'
check "the same update in several PRs is no split" '[pr("delta"; 19, 20, 24) | .moves_with] == [[], [], []]'
ls_check "the scheduled job keeps a split PR out, with the gate's reason" \
  'pr("one"; 588).auto_merge | (.eligible | not) and any(.why[]; startswith("not ready: lockstep update split across PRs"))'
split_of() { # an ecosystem, then titles or packages of a group, one PR each from #50
  jq --arg eco "$1" --argjson names "$(jq -cn '$ARGS.positional' --args "${@:2}")" '.repos[0].prs |= (
      (.[] | select(.number == 10)) as $base
      | [$names | to_entries[] | $base + {number: (50 + .key), headRefName: "dependabot/\($eco)/pr-\(50 + .key)"}
          + (if .value | startswith("group ") then (.value | split(" ")[1:]) as $p
             | {title: "ci: bump the actions group with \($p | length) updates", body: ($p | map("Updates `\(.)` from 4.39.5 to 4.39.6\n") | join(""))}
             else {title: "ci: bump \(.value)", body: ""} end)])' "$ls_fixture" |
    KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq
}
check "two actions of one repository taken to one version in two PRs block both" \
  '[pr("one"; 50, 51) | [.moves_with, .ready_to_merge]] == [[[51], false], [[50], false]]
   and pr("one"; 50).blockers
     == ["lockstep update split across PRs (github/codeql-action/analyze and github/codeql-action/init to 4.39.6): take it together with #51"]' \
  "$(split_of github_actions 'github/codeql-action/init from 4.39.5 to 4.39.6' 'group github/codeql-action/analyze actions/checkout')"
check "a group that carries both of them is whole" \
  'pr("one"; 50) | .moves_with == [] and .ready_to_merge' \
  "$(split_of github_actions 'group github/codeql-action/init github/codeql-action/analyze')"
check "actions of two repositories of one owner tie nothing, nor do two versions of one repository's" \
  '[pr("one"; 50, 51, 52, 53) | .moves_with == [] and .ready_to_merge] == [true, true, true, true]' \
  "$(split_of github_actions 'actions/upload-artifact from 7.0.0 to 7.0.1' 'actions/download-artifact from 7.0.0 to 7.0.1' \
    'github/codeql-action/init from 4.39.5 to 4.39.6' 'github/codeql-action/analyze from 4.39.4 to 4.39.5')"
check "images whose names share a path are not one release" \
  '[pr("one"; 50, 51) | .moves_with == [] and .ready_to_merge] == [true, true]' \
  "$(split_of docker 'ghcr.io/example/api from 1.2.0 to 1.2.1' 'ghcr.io/example/web from 1.2.0 to 1.2.1')"
check "only Dependabot's PRs count: the owner's PR with the other half splits nothing" \
  'pr("one"; 588) | .moves_with == [] and .ready_to_merge' \
  "$(jq '.repos[0].prs |= map(if .number == 590 then .author.login = "example" else . end)' "$ls_fixture" |
    KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq)"
check "only PRs of the same repository count" \
  '[pr("one"; 588), pr("two"; 590) | .moves_with == [] and .ready_to_merge] == [true, true]' \
  "$(jq '.repos = [(.repos[0] | .prs |= map(select(.number != 590))), (.repos[0] | .name = "two" | .prs |= map(select(.number != 588)))]' "$ls_fixture" |
    KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq)"
check "the digest lists a split PR as stuck, with the packages and the version" \
  '.[0].text | contains("- [#588](https://example.com/one/pull/588): lockstep update split across PRs (@vitest/coverage-v8 and vitest to 5.1.2): take it together with #590")' \
  "$(jq -c -f scripts/digest.jq <<<"$ls_signals")"
check "a split that is no major starts no upgrade reviewer, and a major split still gets one" \
  '[.run[] | select(.role == "upgrade-reviewer") | [.prs[].number]] == [[17, 18]]' \
  "$(jq -c '{mode: "sweep", repos, shared_updates, holds: {}, busy: {}, limit: 3}' <<<"$ls_signals" | jq -c -f scripts/agent-plan.jq)"

echo
echo "pull requests"
check "the owner's PRs are kept apart and go stale after 7 days" \
  'repo("alpha") | (.other_prs | map(.number)) == [5] and (.other_prs[0] | .stale and .author == "example")'
check "commit statuses count as checks, like check runs" \
  'pr("beta"; 7) | .checks == "green"'

echo
echo "kogut's own PRs"
check "kogut's PRs are kept apart from the owner's" \
  'repo("alpha") | ([.other_prs[].number] == [5]) and ([.kogut_prs[].number] == [30, 31, 32, 33, 34])'
check "a red kogut PR needs a follow-up commit" \
  'pr_k("alpha"; 30) | .needs == "fix-ci" and .attempts == 0'
check "a review by the owner asks kogut for an answer" \
  'pr_k("alpha"; 31) | .needs == "answer" and (.feedback | map(.kind)) == ["review"]'
check "past the follow-up limit the owner takes over" \
  'pr_k("alpha"; 32) | .needs == "owner" and .attempts == 3'
check "feedback kogut already answered is settled, under its comment name" \
  'pr_k("alpha"; 33) | .needs == "review" and .feedback == []'
check "only feedback from the owner counts, and an approval asks for nothing" \
  'pr_k("alpha"; 34) | .needs == "review" and .feedback == []'
# The same PRs, with their commits, reviews and comments unread.
kogut_unread="$(jq '(.repos[] | select(.name == "alpha") | .prs[] | select(.number | IN(30, 31, 32, 33, 34))).timeline_unread = true' \
  tests/fixtures/state.json | KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq)"
check "a kogut PR whose commits, reviews and comments could not be read needs unread, whatever it would need if read" \
  '[pr_k("alpha"; 30, 31, 32, 33, 34) | [.needs, .timeline_unread]] == [range(5) | ["unread", true]]' "$kogut_unread"
check "so a red one gets no follow-up and no retry, and its attempts and feedback are unknown, not none" \
  'pr_k("alpha"; 30) | .checks == "red" and .retry == null and .attempts == null and .feedback == null' "$kogut_unread"
check "a snapshot from before kogut PRs were marked judges them all as read" \
  '[pr_k("alpha"; 30, 31, 32, 33, 34) | [.needs, .timeline_unread]]
     == [["fix-ci", false], ["answer", false], ["owner", false], ["review", false], ["review", false]]'

echo
echo "tasks the owner hands kogut"
check "a task the owner labelled is ready to start" \
  'task("alpha"; 40) | .needs == "start" and .labeled_by == "example"'
check "a label from anyone else hands kogut nothing" \
  'task("alpha"; 41) | .needs == "unauthorized"'
check "the latest label counts, and a kogut issue is known as one" \
  'task("alpha"; 45) | .needs == "start" and .finding'
check "a kogut PR that names the task carries it on" \
  'task("alpha"; 42) | .needs == "in-progress" and .prs == [30]'
check "once kogut has answered, the task waits for the owner" \
  'task("alpha"; 43) | .needs == "owner"'
check "a reply from the owner hands the task back to kogut" \
  'task("alpha"; 44) | .needs == "start"'
check "a package no Dependabot PR fixes is uncovered, worst first, even when a PR names it" \
  '(repo("alpha") | .findings[] | select(.key == "alerts") | .facts.uncovered) == ["shell-quote", "next"]'
check "only critical and high alerts make a package uncovered" \
  'repo("alpha") | .alerts.uncovered == ["next", "shell-quote"]'
# On delta: #23 stops at a pre-release still in tar's range, #16 and #22 leave one
# of brace-expansion's three ranges open, and ws's range cannot be read.
check "a PR that names a package but leaves an alert open does not cover it" \
  '(repo("delta") | .findings[] | select(.key == "alerts") | .facts.uncovered) == ["tar", "brace-expansion", "ws"]'
check "kogut takes on its own alerts issue while a package is uncovered" \
  'task("alpha"; 46) | .auto and .needs == "start" and .finding'
check "kogut takes on its own issue for a major" \
  'task("alpha"; 48) | .auto and .needs == "start"'
check "kogut leaves its other issues and gone findings alone" \
  '(repo("alpha") | [.tasks[].number] | index(47) == null) and (repo("beta") | .tasks == [])'
check "a marker copied into an issue by someone else makes no task" \
  'repo("alpha") | [.tasks[].number] | index(49) == null'
# delta with only the alerts its PRs fix, then with some of those PRs taken away.
delta_only='(.repos[] | select(.name == "delta") | .alerts.items) |= map(select(.package | IN("vite", "undici", "ms")))'
fixed_only="$(jq "$delta_only" tests/fixtures/state.json | KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq)"
without_19="$(jq "$delta_only"' | (.repos[] | select(.name == "delta") | .prs) |= map(select(.number != 19))' tests/fixtures/state.json |
  KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq)"
without_19_24="$(jq "$delta_only"' | (.repos[] | select(.name == "delta") | .prs) |= map(select(.number | IN(19, 24) | not))' tests/fixtures/state.json |
  KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq)"
check "alerts the PRs fix are covered, and kogut leaves their issue alone" \
  'repo("delta") | .alerts.uncovered == [] and .tasks == []
   and (.findings[] | select(.key == "alerts") | .facts.uncovered) == []' "$fixed_only"
check "a group across several directories covers nothing, as its fixes[] claims nothing" \
  'repo("delta") | .alerts.uncovered == ["undici"] and (.dependabot_prs[] | select(.number == 24) | .fixes) == []' "$without_19"
check "the same update in another directory does not cover an alert" \
  'repo("delta") | .alerts.uncovered == ["undici"]' "$without_19_24"

echo
echo "workflows on the default branch"
check "consecutive failures form a streak, with the last success" \
  'repo("alpha") | .ci_failing == [{id: 1, name: "CI", path: ".github/workflows/ci.yml", action: null, held: null,
     cause: {kind: "unknown", signature: null}, failing_streak: 2, of_runs: 4,
     last_success_at: "2026-10-27T09:00:00Z",
     latest_run: {id: 11, event: "push", conclusion: "failure", created_at: "2026-10-29T09:00:00Z",
                  url: "https://github.com/example/alpha/actions/runs/11"}}]'
check "a failure followed by a pass is flaky, not failing" \
  'repo("alpha") | .ci_flaky == [{name: "Nightly", path: ".github/workflows/nightly.yml", failures: 1, of_runs: 3}]'
check "cancelled runs say nothing about health" \
  'repo("alpha") | [.ci_failing[], .ci_flaky[]] | map(.name) | index("Report") == null'
check "disabled workflows are listed with the reason" \
  'repo("alpha") | .workflows_disabled == [{id: 4, name: "Old nightly", path: ".github/workflows/old-nightly.yml",
     state: "disabled_inactivity", action: {name: "enable", reason: "GitHub disabled it after 60 days without activity"}}]'

# A red or disabled workflow in a fixture repository, by file name.
wf() { echo "(repo(\"$1\") | (.ci_failing + .workflows_disabled)[] | select(.path == \".github/workflows/$2.yml\"))"; }

echo
echo "what kogut may run"
check "a failed run on the current head is retried once" \
  "[$(wf epsilon flaky), $(wf epsilon retried) | .action.name] == [\"rerun\", null]"
check "a failure that keeps coming back is not retried" \
  "$(wf epsilon persistent) | .failing_streak == 3 and .action == null"
check "a red run on an older commit runs again at the head, if the workflow can be started by hand" \
  "[$(wf epsilon stale), $(wf epsilon stale-schedule) | .action.name] == [\"dispatch\", null]"
check "a run too old for GitHub to retry runs again at the head instead" \
  "$(wf epsilon old-head) | .action == {name: \"dispatch\", reason: \"the last run is too old for GitHub to retry\"}"
check "kogut starts a workflow once per head, and nothing while a run is going" \
  "[$(wf epsilon dispatched), $(wf epsilon running) | .action] == [null, null]"
takes_inputs="$(jq '(.repos[] | select(.name == "epsilon") | .workflows[]) += {inputs: true}' tests/fixtures/state.json |
  KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq)"
check "a workflow that takes inputs is not started with their defaults, and the reason for a run is kept for one with an input" \
  "[$(wf epsilon stale), $(wf epsilon old-head)
     | .action == null and (.held | startswith(\"its workflow_dispatch takes inputs, and a run with their defaults may not do the same work\"))]
     == [true, true] and ($(wf epsilon old-head) | .dispatch_with_inputs == {reason: \"the last run is too old for GitHub to retry\"})" \
  "$takes_inputs"
check "its failed run on the head is still retried, since a retry keeps the inputs the run had" \
  "$(wf epsilon flaky) | .action.name == \"rerun\" and .held == null and .dispatch_with_inputs == null" "$takes_inputs"
check "one that takes none, or a snapshot from before inputs were read, is started as before" \
  "$(wf epsilon stale) | .action.name == \"dispatch\" and .dispatch_with_inputs == null" \
  "$(jq '(.repos[] | select(.name == "epsilon") | .workflows[]) += {inputs: false}' tests/fixtures/state.json |
    KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq)"
check "a workflow the owner disabled stays disabled" \
  "$(wf epsilon manual-off) | .state == \"disabled_manually\" and .action == null"

echo
echo "run-workflow.sh: the workflow file and dispatch inputs"
# run-workflow.sh in a copy, with the collection, the App's token and gh faked.
# The rules start the red workflow ios.yml again at the head of main, and kogut's
# PR #9 is open on kogut/xcode. gh serves the workflow file from RW_FILE, or
# fails as RW_READ says, and keeps the body of a dispatch. With RW_SNAPSHOT the
# collection is that snapshot instead, as signals.jq judges it, and gh lists
# RW_RUNS as a workflow's runs on a PR's head. RW_COOLDOWN is the cooldown of
# PR #9, and RW_TIP the commit its branch is on by the time of the dispatch, or
# "fail" for a tip GitHub does not give. RW_RED is what the rules say of ios.yml
# when it is not a plain dispatch.
rw_dir="$(mktemp -d)"
mkdir "$rw_dir/bin" "$rw_dir/wf"
cp -R scripts kogut.config.json "$rw_dir/"
echo 'kogut_app_token() { echo test-token; }' >>"$rw_dir/scripts/lib.sh"
cat >"$rw_dir/scripts/collect.sh" <<'EOF'
#!/usr/bin/env bash
if [ -n "${RW_SNAPSHOT:-}" ]; then
  cp "$RW_SNAPSHOT" "$KOGUT_STATE"
  KOGUT_NOW=2026-10-30T12:00:00Z jq -f "$(dirname "$0")/signals.jq" "$KOGUT_STATE"
  exit
fi
red="${RW_RED:-}"
[ -n "$red" ] || red='"held": null, "action": {"name": "dispatch", "reason": "the last run was on an older commit"}'
echo '{"repos": [{"name": "mobile-task-manager-automation",
  "workflows": [{"id": 7, "name": "iOS build", "path": ".github/workflows/ios.yml", "state": "active"}]}]}' >"$KOGUT_STATE"
echo '{"repos": [{"name": "mobile-task-manager-automation", "error": null, "default_branch": "main",
  "ci_failing": [{"id": 7, "name": "iOS build", "path": ".github/workflows/ios.yml", "latest_run": {"id": 70},
    '"$red"'}],
  "workflows_disabled": [],
  "dependabot_prs": [{"number": 5, "branch": "dependabot/npm_and_yarn/x", "head": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
    "checks": "red", "command": null, "retry": null, "timeline_unread": true, "in_cooldown": false}],
  "kogut_prs": [{"number": 9, "branch": "kogut/xcode", "head": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "needs": "review",
    "cooldown": '"${RW_COOLDOWN:-null}"'}]}]}'
EOF
cat >"$rw_dir/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "${GH_TOKEN:-no-token} $*" >>"$RW_DIR/gh.log"
case "$*" in
  *"/contents/"*)
    case "${RW_READ:-ok}" in
      fail) echo '{"message": "Server Error"}'; echo "gh: Server Error (HTTP 502)" >&2; exit 1 ;;
      missing) echo '{"message": "Not Found"}'; echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
    esac
    cat "$RW_FILE" ;;
  *"/pulls/"*"/files"*) echo app/package.json ;;
  *"/runs?head_sha="*) echo "${RW_RUNS:-[]}" ;;
  *"/git/ref/heads/kogut/xcode"*)
    [ "${RW_TIP:-}" != fail ] || { echo '{"message": "Server Error"}'; echo "gh: Server Error (HTTP 502)" >&2; exit 1; }
    echo "${RW_TIP:-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa}" ;;
  *"/rerun-failed-jobs"*) ;;
  *"/dispatches"*) cat >"$RW_DIR/body" ;;
  *) echo "gh: unexpected $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$rw_dir/bin/gh" "$rw_dir/scripts/collect.sh"
cat >"$rw_dir/wf/choice.yml" <<'EOF'
name: iOS build
on:
  workflow_dispatch:
    inputs:
      runner:
        description: Runner image
        required: true
        default: macos-26
        type: choice
        options:
          - macos-26
          - xcode-27
      verbose:
        description: More output
        type: boolean
  push:
    branches: [main]
jobs:
  build:
    runs-on: ${{ inputs.runner || 'macos-26' }}
EOF
cat >"$rw_dir/wf/flow.yml" <<'EOF'
on:
  workflow_dispatch:
    inputs:
      runner:
        type: choice
        options: [macos-26, xcode-27]
EOF
cat >"$rw_dir/wf/quoted.yml" <<'EOF'
on:
  workflow_dispatch:
    inputs:
      label:
        type: choice
        options:
          - 'say "hi"'
EOF
printf 'on:\n  push:\n' >"$rw_dir/wf/push.yml"
rw_run() { # the file gh serves, then run-workflow.sh's arguments; status, output, gh calls and body, as JSON
  local status=0 out file="$rw_dir/wf/$1"
  shift
  : >"$rw_dir/gh.log"
  rm -f "$rw_dir/body"
  out="$(env -u GH_TOKEN RW_DIR="$rw_dir" RW_FILE="$file" KOGUT_HOLD_FILE=/nonexistent PATH="$rw_dir/bin:$PATH" \
    "$rw_dir/scripts/run-workflow.sh" mobile-task-manager-automation .github/workflows/ios.yml "$@" 2>&1)" || status=$?
  jq -cn --argjson status "$status" --arg out "$out" --rawfile gh "$rw_dir/gh.log" \
    --arg body "$(cat "$rw_dir/body" 2>/dev/null || true)" '{$status, $out, $gh, $body}'
}
refused='.status != 0 and .body == "" and (.gh | contains("/dispatches") | not)'
check "a read of the workflow file that fails says so, and is not taken for a file without workflow_dispatch" \
  "$refused"' and (.out | contains("could not read mobile-task-manager-automation .github/workflows/ios.yml on kogut/xcode (gh: Server Error (HTTP 502)): nothing was done, try again")
     and (contains("cannot be started by hand") | not))' \
  "$(RW_READ=fail rw_run choice.yml dispatch --pr 9 --dry-run)"
check "a file that is not on the branch says so" \
  "$refused"' and (.out | contains("mobile-task-manager-automation has no .github/workflows/ios.yml on kogut/xcode"))' \
  "$(RW_READ=missing rw_run choice.yml dispatch --pr 9 --dry-run)"
check "a file read whole without workflow_dispatch still cannot be started by hand" \
  "$refused"' and (.out | contains("mobile-task-manager-automation .github/workflows/ios.yml cannot be started by hand on kogut/xcode"))' \
  "$(rw_run push.yml dispatch --pr 9 --dry-run)"
check "a read that fails stops a dispatch with inputs on the default branch too" \
  "$refused"' and (.out | contains("could not read mobile-task-manager-automation .github/workflows/ios.yml on main"))' \
  "$(RW_READ=fail rw_run choice.yml dispatch --input runner=xcode-27 --dry-run)"
check "the dry run reads the file on the default branch and shows the inputs it would send" \
  '.status == 0 and .body == "" and (.gh | contains("contents/.github/workflows/ios.yml?ref=main"))
   and (.out | contains("would dispatch: iOS build (.github/workflows/ios.yml) on mobile-task-manager-automation, the last run was on an older commit\ninputs: runner=xcode-27\nnot run: --dry-run"))' \
  "$(rw_run choice.yml dispatch --input runner=xcode-27 --dry-run)"
check "a choice and one of its options go out in the body, as the App" \
  '.status == 0 and (.body | fromjson) == {ref: "main", inputs: {runner: "xcode-27"}}
   and ([.gh | split("\n")[] | select(contains("/dispatches"))] | length == 1 and all(startswith("test-token ")))
   and (.out | contains("started iOS build on main with runner=xcode-27 as kogut-agent[bot]"))' \
  "$(rw_run choice.yml dispatch --input runner=xcode-27)"
check "on a PR's branch the file is read there, and the dispatch goes there" \
  '.status == 0 and (.body | fromjson) == {ref: "kogut/xcode", inputs: {runner: "macos-26"}}
   and (.gh | contains("contents/.github/workflows/ios.yml?ref=kogut/xcode"))' \
  "$(rw_run choice.yml dispatch --pr 9 --input runner=macos-26)"
check "the tip of the PR's branch is the last thing read before the dispatch" \
  '.status == 0 and ([.gh | split("\n")[] | select(. != "")][-2:]
     | (.[0] | contains("/git/ref/heads/kogut/xcode")) and (.[1] | contains("/dispatches")))' \
  "$(rw_run choice.yml dispatch --pr 9)"
rw_moved=cccccccccccccccccccccccccccccccccccccccc
for dry in '' ' --dry-run'; do
  # shellcheck disable=SC2086 # the flag is split on purpose
  check "a branch that moved since it was judged is not started: dispatch --pr$dry" \
    "$refused"' and (.out | contains("#9: kogut/xcode moved from aaaaaaa to ccccccc since it was judged: nothing was started, run this again"))' \
    "$(RW_TIP=$rw_moved rw_run choice.yml dispatch --pr 9$dry)"
done
check "nor is one whose tip could not be read" \
  "$refused"' and (.out | contains("#9: the tip of kogut/xcode could not be read: nothing was started, try again"))' \
  "$(RW_TIP=fail rw_run choice.yml dispatch --pr 9)"
check "a kogut PR in the cooldown on what it locks is not started, and the refusal says until when" \
  "$refused"' and (.out | contains("#9 is still in the cooldown on what it locks (until 2026-12-20T10:00:00Z; not dated: vite@8.0.0 was not read): a run on its branch has the repository'"'"'s secrets"))' \
  "$(RW_COOLDOWN='{"held": true, "until": "2026-12-20T10:00:00Z", "unread": ["vite@8.0.0 was not read"]}' rw_run choice.yml dispatch --pr 9)"
check "one whose cooldown is over is" \
  '.status == 0 and (.body | fromjson) == {ref: "kogut/xcode"}' \
  "$(RW_COOLDOWN='{"held": false, "until": null, "unread": []}' rw_run choice.yml dispatch --pr 9)"
check "without inputs the body carries only the ref, and the default branch's file is not read" \
  '.status == 0 and (.body | fromjson) == {ref: "main"} and (.gh | contains("/contents/") | not)' \
  "$(rw_run choice.yml dispatch)"
rw_takes='"action": null, "held": "its workflow_dispatch takes inputs", "dispatch_with_inputs": {"reason": "the last run was on an older commit"}'
check "a workflow that takes inputs is refused without one, and the refusal says why" \
  "$refused"' and (.out | contains("the rules call for no action, not dispatch: its workflow_dispatch takes inputs"))' \
  "$(RW_RED="$rw_takes" rw_run choice.yml dispatch)"
check "with one named it is started, for the reason the rules keep" \
  '.[0].status == 0 and (.[0].out | contains("on mobile-task-manager-automation, the last run was on an older commit\ninputs: runner=xcode-27"))
   and .[1].status == 0 and (.[1].body | fromjson) == {ref: "main", inputs: {runner: "xcode-27"}}' \
  "$({ RW_RED="$rw_takes" rw_run choice.yml dispatch --input runner=xcode-27 --dry-run
       RW_RED="$rw_takes" rw_run choice.yml dispatch --input runner=xcode-27; } | jq -cs .)"
check "an input names no run the rules hold for another reason" \
  "$refused"' and (.out | contains("the rules call for no action, not dispatch: its file could not be read"))' \
  "$(RW_RED='"action": null, "held": "its file could not be read"' rw_run choice.yml dispatch --input runner=xcode-27)"
check "the body is built by jq, so a quote in an option stays inside its value" \
  '.status == 0 and (.body | fromjson) == {ref: "main", inputs: {label: "say \"hi\""}}' \
  "$(rw_run quoted.yml dispatch --input 'label=say "hi"')"
check "an input the file does not declare is refused, with the ones it does" \
  "$refused"' and (.out | contains("image is not an input of .github/workflows/ios.yml on main (it declares runner, verbose)"))' \
  "$(rw_run choice.yml dispatch --input image=xcode-27)"
check "a value that is not one of the options is refused" \
  "$refused"' and (.out | contains("runner takes one of macos-26, xcode-27, not bogus"))' \
  "$(rw_run choice.yml dispatch --input runner=bogus)"
check "an input that is not a choice is refused" \
  "$refused"' and (.out | contains("verbose is a boolean input of .github/workflows/ios.yml on kogut/xcode: kogut passes only a choice"))' \
  "$(rw_run choice.yml dispatch --pr 9 --input verbose=true)"
check "options in a flow-style list are refused, as a form kogut cannot read with certainty" \
  "$refused"' and (.out | contains("kogut cannot read its inputs with certainty (line 6: options as a flow-style list), so it passes none"))' \
  "$(rw_run flow.yml dispatch --input runner=xcode-27)"
check "an input given twice is refused before anything is read" \
  "$refused"' and .gh == "" and (.out | contains("--input runner is given twice"))' \
  "$(rw_run choice.yml dispatch --input runner=xcode-27 --input runner=macos-26)"
for call in 'rerun' 'rerun --pr 9' 'enable'; do
  # shellcheck disable=SC2086 # the call is split on purpose
  check "--input with $call is refused before anything is read" \
    "$refused"' and .gh == "" and (.out | contains("--input goes with dispatch, not '"${call%% *}"'"))' \
    "$(rw_run choice.yml $call --input runner=xcode-27)"
done
check "a red Dependabot PR whose timeline could not be read is not retried, and the refusal says why" \
  "$refused"' and .gh == "" and (.out | contains("#5: the rules call for no retry (checks: red, command: none, its head commit and comments could not be read: try again)"))' \
  "$(rw_run choice.yml rerun --pr 5 --dry-run)"
check "an input name GitHub would not take is refused" \
  "$refused"' and .gh == "" and (.out | contains("not an input name: run ner"))' \
  "$(rw_run choice.yml dispatch --input 'run ner=x')"

# A retry on a PR, as signals.jq judges tests/fixtures/pr-retry.json under this
# repository's name: the file gh serves at the PR's head, the workflow's runs it
# lists there, then the workflow and the rest of the call.
jq '.repos[0].name = "mobile-task-manager-automation"' tests/fixtures/pr-retry.json >"$rw_dir/pr-retry.json"
printf 'on:\n  pull_request:\njobs:\n  report:\n    steps:\n      - uses: actions/upload-pages-artifact@v4\n' >"$rw_dir/wf/pages.yml"
rr_run() {
  local status=0 out file="$rw_dir/wf/$1" runs="$2"
  shift 2
  : >"$rw_dir/gh.log"
  out="$(env -u GH_TOKEN RW_DIR="$rw_dir" RW_FILE="$file" RW_RUNS="$runs" RW_SNAPSHOT="$rw_dir/pr-retry.json" \
    KOGUT_HOLD_FILE=/nonexistent PATH="$rw_dir/bin:$PATH" \
    "$rw_dir/scripts/run-workflow.sh" mobile-task-manager-automation "$@" 2>&1)" || status=$?
  jq -cn --argjson status "$status" --arg out "$out" --rawfile gh "$rw_dir/gh.log" '{$status, $out, $gh}'
}
failed_run() { jq -cn --argjson id "$1" '[{id: $id, status: "completed", conclusion: "failure", run_attempt: 1}]'; }
not_retried='.status != 0 and (.gh | contains("rerun-failed-jobs") | not)'
check "a PR's run the rules hold back for Pages is refused with the reason, and nothing is retried" \
  "$not_retried"' and (.out | contains("#5: the rules hold Report back from a retry on 0000000: run 106, as it deploys to Pages"))' \
  "$(rr_run push.yml "$(failed_run 106)" .github/workflows/report.yml rerun --pr 5)"
check "with every failed run held back, the refusal names each and why" \
  "$not_retried"' and (.out | contains("#2: the rules call for no retry (checks: red, command: none), and hold back run 102 of Report, as it deploys to Pages"))' \
  "$(rr_run push.yml '[]' .github/workflows/report.yml rerun --pr 2)"
check "a kogut PR's run whose workflow file could not be read is refused too" \
  "$not_retried"' and (.out | contains("#22: the rules hold Nightly back from a retry on 0000000: run 123, as its workflow file could not be read"))' \
  "$(rr_run push.yml "$(failed_run 123)" .github/workflows/nightly.yml rerun --pr 22)"
check "the run the rules name is retried, and only that one, as the App, after its file at the head was read" \
  '.status == 0 and ([.gh | split("\n")[] | select(contains("rerun-failed-jobs"))]
     | length == 1 and all(startswith("test-token ") and contains("/actions/runs/105/")))
   and (.gh | contains("contents/.github/workflows/ci.yml?ref=0000000000000000000000000000000000000005"))' \
  "$(rr_run push.yml "$(failed_run 105)" .github/workflows/ci.yml rerun --pr 5)"
check "a workflow that deploys to Pages at the PR's head is not retried, though its file on main does not" \
  "$not_retried"' and (.out | contains("#5: .github/workflows/ci.yml deploys to Pages at 0000000"))' \
  "$(rr_run pages.yml "$(failed_run 105)" .github/workflows/ci.yml rerun --pr 5)"
check "a read of the file at the PR's head that fails stops the retry" \
  "$not_retried"' and (.out | contains("could not read mobile-task-manager-automation .github/workflows/ci.yml on 0000000000000000000000000000000000000005"))' \
  "$(RW_READ=fail rr_run push.yml "$(failed_run 105)" .github/workflows/ci.yml rerun --pr 5)"
rm -rf "$rw_dir"

# dispatch-inputs.awk on its own: what it reads, and the forms it refuses.
inputs_of() { # a workflow file's text; the status and output of the reading, as JSON
  local status=0 out
  out="$(printf '%s\n' "$1" | awk -f scripts/dispatch-inputs.awk)" || status=$?
  jq -cn --argjson status "$status" --arg out "$out" '{$status, $out}'
}
wd='on:
  workflow_dispatch:
    inputs:
      r:'
check "a compact list, quoted options, comments and a block description are read" \
  '. == {status: 0, out: "input\tr\tchoice\noption\tr\ta\noption\tr\tb c\noption\tr\t1.10"}' \
  "$(inputs_of "$wd
        # the runner
        description: |
          Which one: a or \"b c\"
          # still the description
        type: \"choice\" # quoted, as some write it
        options:
        - a
        - b c # two words
        - \"1.10\"
  push:
    branches: [main]")"
check "a file whose workflow_dispatch declares nothing has no inputs" \
  '. == {status: 0, out: ""}' "$(inputs_of 'on: [push, workflow_dispatch]')"
for form in \
  '        type: choice
        options:
          - &x a|an anchor, an alias or a tag' \
  '        type: choice
        options:
          - *x|an anchor, an alias or a tag' \
  '        type: !!str choice|an anchor, an alias or a tag' \
  '        type: choice
        options:
          - 16.4|a value YAML may read as a boolean, a number, a date or null' \
  '        type: choice
        options:
          - yes|a value YAML may read as a boolean, a number, a date or null' \
  '        type: choice
        options:
          - "a\"b"|an escape in a quoted value' \
  '        type: choice
        options:
          - a
            b|an option of r kogut cannot read' \
  '        <<: *base|a property of input r kogut cannot read' \
  '        type: choice
        type: string|a second type in input r' \
  '        deprecationMessage: old|an input property kogut does not know: deprecationMessage' \
  '        description: "goes on
          past its line"|a quoted value that goes on past its line' \
  "$(printf '        type:\tchoice')|a tab" \
  '        type: choice
      r:
        type: choice|a second input named r'; do
  check "a form kogut cannot read with certainty is refused: ${form##*|}" \
    '. as $r | $r.status == 1 and ($r.out | test("^line [0-9]+: ") and contains(": " + $r.why))' \
    "$(inputs_of "$wd
${form%|*}" | jq -c --arg why "${form##*|}" '. + {why: $why}')"
done

echo
echo "dependabot-command.sh: what GitHub answers"
# dependabot-command.sh in a copy, where the rules call for a rebase of PR #3.
# gh answers the comment as DC_POST says and the reactions as DC_SEEN says, with
# GitHub's error on stdout when it fails, as gh prints it, and no wait is real.
dc_dir="$(mktemp -d)"
mkdir "$dc_dir/bin"
cp -R scripts kogut.config.json "$dc_dir/"
cat >"$dc_dir/scripts/collect.sh" <<'EOF'
#!/usr/bin/env bash
echo '{"repos": [{"name": "flakemetry", "error": null, "dependabot_prs": [{"number": 3, "title": "bump x",
  "command": {"name": "rebase", "reason": "behind"}}]}]}'
EOF
cat >"$dc_dir/bin/gh" <<'EOF'
#!/usr/bin/env bash
refuse() { echo '{"message": "Resource not accessible", "status": "403"}'; echo "gh: Resource not accessible (HTTP 403)" >&2; exit 1; }
case "$*" in
  "api user "*) jq -r .owner "$DC_DIR/kogut.config.json" ;;
  *"-X POST repos/"*"/issues/3/comments "*)
    case "${DC_POST:-ok}" in
      refused) refuse ;;
      odd) echo 'null null' ;;
      *) echo "77 https://github.test/c/77" ;;
    esac ;;
  *"/issues/comments/77/reactions "*)
    echo read >>"$DC_DIR/reads"
    [ "$(wc -l <"$DC_DIR/reads")" -gt "${DC_FAILS:-0}" ] || refuse
    echo 1 ;;
  *) echo "gh: unexpected $*" >&2; exit 1 ;;
esac
EOF
printf '#!/usr/bin/env bash\n' >"$dc_dir/bin/sleep"
chmod +x "$dc_dir/bin/gh" "$dc_dir/bin/sleep" "$dc_dir/scripts/collect.sh"
dc_run() { # the status and output of the command in the copy, as JSON
  local status=0 out
  rm -f "$dc_dir/reads"
  out="$(env -u GH_TOKEN DC_DIR="$dc_dir" KOGUT_HOLD_FILE=/nonexistent PATH="$dc_dir/bin:$PATH" \
    "$dc_dir/scripts/dependabot-command.sh" flakemetry 3 rebase 2>&1)" || status=$?
  jq -cn --argjson status "$status" --arg out "$out" '{$status, $out}'
}
check "a comment that went out is named, with Dependabot's thumbs-up" \
  '.status == 0 and (.out | contains("asked: @dependabot rebase on flakemetry #3") and contains("https://github.test/c/77")
     and contains("Dependabot acknowledged the command"))' "$(dc_run)"
check "a comment GitHub refused is reported as not posted, never as asked" \
  '.status == 1 and (.out | contains("flakemetry #3: the comment was not posted") and (contains("asked:") | not))' \
  "$(DC_POST=refused dc_run)"
check "an answer without a numeric id is no comment" \
  '.status == 1 and (.out | contains("flakemetry #3: GitHub'"'"'s answer names no comment") and (contains("asked:") | not))' \
  "$(DC_POST=odd dc_run)"
check "a read of the thumbs-up that fails is tried again, since the command is out" \
  '.status == 0 and (.out | contains("asked: @dependabot rebase") and contains("Dependabot acknowledged the command"))' \
  "$(DC_FAILS=1 dc_run)"
rm -rf "$dc_dir"

echo
echo "hygiene"
check "a well-kept repository has no hygiene issues" \
  'repo("alpha") | .hygiene_issues == []'
check "every gap is reported" \
  'repo("beta") | .hygiene_issues as $issues
   | ["no required status checks", "auto-merge is disabled", "no .github/dependabot.yml",
      "Dependabot alerts are disabled", "no commits on main for 50 days", "no local clone", "merged branches are not deleted"]
   | all(. as $gap | any($issues[]; startswith($gap)))'
check "a missing clone is named without the path to it on this machine" \
  'repo("beta") | .hygiene.local_clone == {path: "/tmp/beta", present: false}
     and .hygiene_notes == ["no local clone of it (beta)"] and (.hygiene_issues | tostring | contains("/tmp/") | not)'
check "idleness counts commits on the default branch, not pushes to other branches" \
  'repo("beta") | .hygiene.days_since_commit == 50'
check "a repository that failed to collect keeps its error and nothing else" \
  'repo("gamma") == {name: "gamma", error: "gh: Not Found (HTTP 404)"}'

echo
echo "alerts"
check "alerts are counted by severity" \
  'repo("alpha") | .alerts | .total == 4 and .by_severity == {critical: 1, high: 1, medium: 1, low: 1}'
check "alerts are grouped per package, worst first" \
  'repo("alpha") | .alerts.packages | map(.package) == ["shell-quote", "next", "extract-zip"]'
check "a package carries its worst alert, its count and every fixed version" \
  'repo("alpha") | .alerts.packages[1] == {package: "next", severity: "high", count: 2,
     patched: ["16.3.8", "16.3.9"], url: "https://github.com/example/alpha/security/dependabot/1"}'
check "an alert without a fix leaves the fixed versions empty" \
  'repo("alpha") | .alerts.packages[2].patched == []'
check "a repository without alerts has an empty summary" \
  'repo("beta") | .alerts == {total: 0, by_severity: {}, packages: [], uncovered: [], dismissable: [], not_possible: [], not_possible_status: null}'

echo
echo "findings tracked as issues"
check "a workflow red for two runs is a finding with a stable key" \
  'repo("alpha") | .findings[] | select(.key == "ci:.github/workflows/ci.yml")
   | .auto and .facts.failing_streak == 2 and .slug == "ci-github-workflows-ci-yml"'
check "a flaky workflow is not a finding" \
  'repo("alpha") | [.findings[] | select(.kind == "ci") | .facts.workflow] == ["CI"]'
check "a single red run becomes a finding only once it is a day old" \
  '(repo("delta") | .ci_failing | length) == 2
   and (repo("delta") | [.findings[] | select(.kind == "ci") | .facts.workflow]) == ["Report"]'
check "a red Dependabot Updates run is reported but is not a finding" \
  '(repo("delta") | any(.ci_failing[]; .path == "dynamic/dependabot/dependabot-updates"))
   and (repo("delta") | [.findings[] | select(.kind == "ci")] == [])' \
  "$(jq '(.repos[] | select(.name == "delta") | .workflows[] | select(.name == "Report") | .path) = "dynamic/dependabot/dependabot-updates"' tests/fixtures/state.json |
    KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq)"
check "a disabled workflow is a finding" \
  'repo("alpha") | any(.findings[]; .key == "workflow-disabled:.github/workflows/old-nightly.yml" and .facts.state == "disabled_inactivity")'
check "critical and high alerts are one finding, worst first" \
  'repo("alpha") | .findings[] | select(.key == "alerts") | .facts.packages | map(.package) == ["shell-quote", "next"]'
unread="$(jq '(.repos[] | select(.name == "alpha")) |= (.dependabot_config = null | .required_checks = [] | .required_checks_unread = true)' tests/fixtures/state.json |
  KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq)"
check "a file or a rule that could not be read is not reported as missing" \
  'repo("alpha") | .hygiene_issues == []' "$unread"
check "the merge gate still blocks when the required checks could not be read" \
  'pr("alpha"; 1) | (.ready_to_merge | not) and any(.blockers[]; startswith("no required checks"))' "$unread"
check "a file that is really missing is still reported" \
  'repo("beta") | any(.hygiene_issues[]; . == "no .github/dependabot.yml")'
check "hygiene gaps are one finding, and a well-kept repository has none" \
  '(repo("beta") | any(.findings[]; .key == "hygiene")) and (repo("alpha") | all(.findings[]; .key != "hygiene"))'
# alpha has no gap. Its clone is missing, or its alerts could not be read.
only_notes="$(jq -c '(.repos[] | select(.name == "alpha")) |= (.local_clone = {path: "/Users/someone/dev/alpha", present: false} | .alerts = {status: "unavailable", items: []})' tests/fixtures/state.json |
  KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq)"
check "a missing local clone or an unread alert list is in the report and the digest, and is no finding" \
  'repo("alpha") | .hygiene_issues == ["Dependabot alerts could not be read", "no local clone of it (alpha)"]
     and .hygiene_notes == .hygiene_issues and all(.findings[]; .key != "hygiene")' "$only_notes"
check "the digest says so and stays yellow" \
  '.[] | select(.name == "alpha") | .text | contains("**Hygiene:** Dependabot alerts could not be read; no local clone of it (alpha)")' \
  "$(jq -c -f scripts/digest.jq <<<"$only_notes")"
check "next to a real gap they stay out of the finding, so no path on this machine reaches an issue" \
  '(repo("beta") | .findings[] | select(.key == "hygiene") | .facts.issues)
     | length == 6 and all(.[]; startswith("no local clone") | not) and (tostring | contains("/tmp/") | not)'
check "majors are grouped per npm scope and wait for the model" \
  'repo("delta") | .findings[] | select(.key == "major:@opentelemetry/*")
   | (.auto | not) and (.facts.prs | map(.number)) == [11, 12] and .slug == "major-at-opentelemetry"'
check "an unscoped major is a finding of its own, with its versions" \
  'repo("delta") | .findings[] | select(.key == "major:left-pad") | .facts.prs[0].versions == ["left-pad 0.0.3 → 0.0.4"]'

# The issue policy in scripts/issues.jq, run on a fixture repository's findings
# with the given open issues and diagnoses.
plan() {
  jq -c -n -L scripts --argjson d "$(jq -c --arg r "$1" '.repos[] | select(.name == $r)' <<<"$signals")" \
    --argjson issues "$2" --argjson texts "$3" \
    'include "issues"; plan($d; $issues; $texts; "2026-10-30"; "https://example.com/kogut")'
}

echo
echo "issue policy"
fresh="$(plan alpha '[]' '{}')"
check "auto findings are opened, and a major without a diagnosis is not" \
  'map({action, title}) == [
     {action: "open", title: "CI: CI is failing on main"},
     {action: "open", title: "CI: Old nightly is disabled"},
     {action: "open", title: "Security: critical and high Dependabot alerts"},
     {action: "skip", title: "Major upgrade: @opentelemetry/*"}]' "$fresh"
check "a diagnosis opens the issue for a major and leads its body" \
  '.[] | select(.title == "Major upgrade: @opentelemetry/*") | .action == "open"
   and (.body | startswith("Needs a migration.\n\n<!-- kogut-facts -->"))
   and (.body | contains("- #2: @opentelemetry/core 2.12.0 → 3.0.0"))' \
  "$(plan alpha '[]' '{"major-at-opentelemetry": "Needs a migration.\n"}')"
existing="$(jq -c -n --argjson fresh "$fresh" '[
  {number: 7, title: "CI: CI is failing on main", url: "u7", key: "ci:.github/workflows/ci.yml",
   body: "Old diagnosis.\n\n<!-- kogut-facts -->\nstale facts\n<!-- kogut-finding: ci:.github/workflows/ci.yml -->"},
  {number: 8, title: "Repository hygiene gaps", url: "u8", key: "hygiene", body: "gaps"},
  ($fresh[] | select(.title | startswith("Security")) | {number: 9, title, url: "u9", key, body}),
  {number: 10, title: "Not filed by kogut", url: "u10", key: null, body: "no key"}]')"
kept="$(plan alpha "$existing" '{}')"
check "an issue gets fresh facts and keeps its diagnosis" \
  '.[] | select(.number == 7) | .action == "update"
   and (.body | startswith("Old diagnosis.\n\n<!-- kogut-facts -->"))
   and (.body | contains("Failed runs in a row on the default branch: 2 of the last 4"))' "$kept"
check "a new diagnosis replaces the old one" \
  '.[] | select(.number == 7) | (.body | startswith("New diagnosis.")) and (.body | contains("Old diagnosis") | not)' \
  "$(plan alpha "$existing" '{"ci-github-workflows-ci-yml": "New diagnosis."}')"
check "an issue that already reads right is left alone" \
  '.[] | select(.number == 9) | .action == "keep"' "$kept"
check "an issue whose finding is gone is closed, saying why" \
  '.[] | select(.number == 8) | .action == "close" and (.comment | contains("no hygiene gaps are left"))' "$kept"
# alpha without a gap again, with one of the settings the gaps come from unread.
hygiene_kept() { # a jq change to alpha's raw state; what the plan does with the open hygiene issue
  local d
  d="$(jq "(.repos[] | select(.name == \"alpha\")) |= ($1)" tests/fixtures/state.json | KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq)"
  signals="$d" plan alpha "$existing" '{}' | jq -c '[.[] | select(.number == 8) | .action]'
}
check "an open hygiene issue is kept while a setting it depends on could not be read" \
  'map(.[]) == ["keep", "keep", "keep", "keep", "keep"]' \
  "$({ hygiene_kept '.required_checks_unread = true'; hygiene_kept '.alerts = {status: "unavailable", items: []}'; hygiene_kept '.dependabot_config = null'
    hygiene_kept '.repo.allow_auto_merge = null'; hygiene_kept '.repo.delete_branch_on_merge = null'; } | jq -cs .)"
check "an issue without a kogut key is never touched" \
  'all(.[]; .number != 10)' "$kept"

# The progress report in scripts/progress.jq, on a fixed set of search results.
progress="$(jq -c --arg format json -f scripts/progress.jq tests/fixtures/progress.json)"
report="$(jq -r --arg format markdown -f scripts/progress.jq tests/fixtures/progress.json)"
p_repo='def p($n): .repos[] | select(.name == $n);'

echo
echo "the Node runtime"
rt_fixture=tests/fixtures/runtime.json
rt_clock=2026-11-03T12:00:00Z
# A one-repository snapshot with the given pin and engines ("" for none).
rt_state() {
  jq -c --arg pin "$1" --arg engines "${2:-}" '.repos[0].runtime = {file: ".nvmrc",
      pin: (if $pin == "" then null else $pin end),
      engines: (if $engines == "" then null else $engines end), read_error: false}' "$rt_fixture"
}
rt_signals() { KOGUT_NOW="${1:-$rt_clock}" jq -c -f scripts/signals.jq; }
rt() { rt_state "$1" "${2:-}" | rt_signals "${3:-}"; }
# One repository per [pin, engines] row, to check a whole table at once.
rt_table() {
  jq -c --argjson rows "$1" '.repos[0] as $r
    | .repos = [$rows[] | $r + {runtime: {file: ".nvmrc", pin: .[0], engines: .[1], read_error: false}}]' "$rt_fixture" | rt_signals
}
no_runtime_finding='.repos[0] | all(.findings[]; .key != "runtime:node")'
rt_eol="$(rt 20 '>=22.18')"
rt_maintenance="$(rt 24)"
rt_outside="$(rt 22.10.0 '>=22.18')"
rt_no_schedule="$(rt_state 20 '>=22.18' | jq -c '.node_schedule = null' | rt_signals)"
rt_read_error="$(rt_state 20 '>=22.18' | jq -c '.repos[0].runtime.read_error = true' | rt_signals)"

check "a line past its end of life is a finding, and names the Active LTS" \
  '.repos[0] | (.runtime | .line == 20 and .phase == "eol" and .since == "2026-04-30" and .active_lts == 26 and .flagged)
   and (.findings[] | select(.key == "runtime:node")
     | .auto and .kind == "runtime" and .slug == "runtime-node" and .title == "Runtime: Node 20 is past its end of life")' "$rt_eol"
check "a line past its end of life is a finding even when it fits engines" \
  '.repos[0] | (.runtime | .phase == "eol" and (.conflict | not) and .flagged) and any(.findings[]; .key == "runtime:node")' "$(rt 20 '>=18')"
check "a line on maintenance is said, but is not a finding" \
  '.repos[0].runtime | .phase == "maintenance" and .since == "2026-10-20" and .active_lts == 26 and (.flagged | not)' "$rt_maintenance"
check "a line on maintenance opens no issue" "$no_runtime_finding" "$rt_maintenance"
check "the Active LTS line is not a finding" \
  '(.repos[0].runtime | .phase == "active" and .since == null and (.flagged | not))' "$(rt 26)"
check "a Current line is not a finding, and the clock decides the phase" \
  '(.repos[0].runtime | .phase == "current" and .active_lts == 24 and (.flagged | not))' "$(rt 26 '' 2026-08-01T00:00:00Z)"
check "there may be no Active LTS line for a few days" \
  '.repos[0].runtime.active_lts == null' "$(rt 24 '' 2026-10-25T00:00:00Z)"
check "a line not in the schedule or not started is unknown, and not a finding" \
  'all(.repos[]; .runtime.phase == "unknown" and (.runtime.flagged | not))' "$(rt_table '[["99",""],["27",""]]')"
check "a pin may be a full version, with a v, or an LTS codename" \
  '[.repos[].runtime.line] == [20, 20, 20, 20]' "$(rt_table '[["20",""],["20.11.1",""],["v20.11",""],["lts/iron",""]]')"
check "a pin that names no fixed line is not judged" \
  'all(.repos[]; .runtime.line == null and .runtime.phase == "unknown" and (.runtime.flagged | not))' \
  "$(rt_table '[["lts/*",""],["node",""],["stable",""],["lts/nope",""]]')"
check "a pin outside engines is a finding, even on a supported line" \
  '.repos[0] | (.runtime | .phase == "maintenance" and .conflict and .flagged)
   and (.findings[] | select(.key == "runtime:node") | .title == "Runtime: Node 22 in .nvmrc is outside engines" and .facts.conflict)' "$rt_outside"
check "a pin that fits engines is not a conflict: a bare major is the whole line" \
  'all(.repos[]; .runtime.conflict == false and .runtime.engines_readable)' \
  "$(rt_table '[["22",">=22.18"],["22","^22.22.1 || >=24"],["24","^22.22.1 || >=24"],["22.22.1","^22.22.1 || >=24"],
     ["26",">= 24"],["22.18.5","~22.18.0"],["22","~22"],["22.5.0","<=22"],["22.1.5","22.1"],["24","24.x"],["26","*"],
     ["22.1.0","=22.1.0"],["22",">=22 <24"],["22",">22.18.0 <22.19"],["lts/jod",">=22"],["v22.18.0",">=22.18"],
     ["26",">=22.18 || <20"],["22.18.0","<=22.18.0"]]')"
check "a pin outside engines is a conflict, for each kind of comparator" \
  'all(.repos[]; .runtime.conflict == true and .runtime.engines_readable)' \
  "$(rt_table '[["20",">=22.18"],["23","^22.22.1 || >=24"],["22.1.0","^22.22.1 || >=24"],["22.19.0","~22.18.0"],["26","^24"],
     ["22.0.0","<22"],["22.5.0",">22"],["22.1.9",">22.1"],["22.18.0",">22.18.0"],["24",">=22 <24"],["26","24.x"],
     ["22.2.0","22.1"],["lts/iron",">=22"],["23","<=22"],["24.0.0","~22"],["22.19.0","<=22.18.0"]]')"
check "a range kogut cannot read is never a conflict" \
  'all(.repos[]; .runtime.conflict == false and (.runtime.engines_readable | not) and (.runtime.flagged | not))' \
  "$(rt_table '[["26","22 - 24"],["26",">=22 garbage"],["26","^0.12"],["26",""],["26",">=22 ||"],["26","22.0.0-rc.1"],["26","latest"]]')"
check "engines without a pin, or a pin without engines, is no conflict" \
  'all(.repos[]; .runtime.conflict == false and (.runtime.flagged | not))' "$(rt_table '[[null,">=22.18"],["26",null]]')"
check "no pin means no finding" \
  '.repos[0] | (.runtime | .pin == null and .judged and (.flagged | not)) and all(.findings[]; .key != "runtime:node")' "$(rt '' '>=22.18')"
check "without the schedule the phase is unknown and nothing is flagged" \
  '.repos[0] | (.runtime | .phase == "unknown" and .active_lts == null and (.judged | not) and (.flagged | not))
   and all(.findings[]; .key != "runtime:node")' "$rt_no_schedule"
check "a file that could not be read flags nothing" \
  '.repos[0] | (.runtime | (.judged | not) and (.flagged | not)) and all(.findings[]; .key != "runtime:node")' "$rt_read_error"
check "a snapshot from before the runtime was collected flags nothing" \
  '.repos[0].runtime | (.judged | not) and (.flagged | not)' "$(rt_signals <"$rt_fixture")"

rt_plan() {
  jq -c -n -L scripts --argjson d "$(jq -c '.repos[0]' <<<"$1")" --argjson issues "$2" \
    'include "issues"; plan($d; $issues; {}; "2026-11-03"; "https://example.com/kogut")'
}
rt_issue='[{"number": 5, "title": "Runtime: Node 20 is past its end of life", "url": "u5", "key": "runtime:node", "body": "old"}]'
check "the issue's facts name the pin, the line, the Active LTS and engines" \
  '.[0] | .action == "open" and .key == "runtime:node" and (.body
     | contains("- Pin: `20` in `.nvmrc`\n- Node 20: past its end of life since 2026-04-30\n- Active LTS: Node 26\n- `engines.node`: `>=22.18`, which the pin does not satisfy")
       and contains("<!-- kogut-finding: runtime:node -->"))' "$(rt_plan "$rt_eol" '[]')"
check "the facts of a pin outside engines on maintenance say so" \
  '.[0].body | contains("- Pin: `22.10.0` in `.nvmrc`\n- Node 22: on maintenance since 2025-10-21")' "$(rt_plan "$rt_outside" '[]')"
check "once the pin is fine, the issue closes and says why" \
  '.[0] | .action == "close" and .number == 5 and (.comment | contains("the Node pin is no longer past its end of life or outside `engines`"))' \
  "$(rt_plan "$(rt 26 '>=22.18')" "$rt_issue")"
check "once the pin is gone, the issue closes" \
  '.[0].action == "close"' "$(rt_plan "$(rt '')" "$rt_issue")"
check "an issue stays open when the schedule could not be read" \
  '.[0] | .action == "keep" and .number == 5' "$(rt_plan "$rt_no_schedule" "$rt_issue")"
check "an issue stays open when a file could not be read" \
  '.[0] | .action == "keep" and .number == 5' "$(rt_plan "$rt_read_error" "$rt_issue")"

rt_digest() { jq -c -f scripts/digest.jq <<<"$1"; }
check "the digest mentions a line on maintenance and stays green" \
  '.[0] | .status == "green" and (.text | contains("**Node:** `24` in `.nvmrc`, on maintenance. Active LTS: 26.") and contains("Nothing needs you."))' \
  "$(rt_digest "$rt_maintenance")"
check "a line past its end of life makes the digest yellow" \
  '.[0] | .status == "yellow" and (.text | contains("**Node:** `20` in `.nvmrc`, past its end of life, outside `engines` `>=22.18`. Active LTS: 26.") and (contains("Nothing needs you.") | not))' \
  "$(rt_digest "$rt_eol")"
check "a pin outside engines makes the digest yellow" \
  '.[0] | .status == "yellow" and (.text | contains("on maintenance, outside `engines` `>=22.18`"))' "$(rt_digest "$rt_outside")"
check "a supported line, or a pin kogut could not judge, stays out of the digest" \
  'all(.[]; .status == "green" and (.text | contains("**Node") | not))' \
  "$(rt_digest "$(rt_table '[["26",null],[null,">=22.18"]]')")"
check "without the schedule the digest says nothing about the pin" \
  '.[0] | .status == "green" and (.text | contains("**Node") | not)' "$(rt_digest "$rt_no_schedule")"

echo
echo "old secrets"
sec_signals() { KOGUT_NOW=2026-11-03T12:00:00Z jq -c -f scripts/signals.jq; }
sec_fixture=tests/fixtures/secrets.json
sec_mixed="$(sec_signals <"$sec_fixture")"
# The fixture's repository with only the named secrets left.
sec_only() { jq -c --argjson names "$1" '.repos[0].secrets.items |= map(select(.name | IN($names[])))' "$sec_fixture" | sec_signals; }
sec_one="$(sec_only '["OLD_PAT", "NEW_TOKEN"]')"
sec_none_stale="$(sec_only '["NEW_TOKEN", "JUST_UNDER", "NEVER_EXPIRES"]')"
sec_unavailable="$(jq -c '.repos[0].secrets = {status: "unavailable", items: []}' "$sec_fixture" | sec_signals)"
sec_helpers='def item($n): .repos[0].secrets.items[] | select(.name == $n);
  def no_finding: .repos[0] | all(.findings[]; .key != "secrets:age");'

check "a secret is stale from the warning age, and not a second before it" \
  "$sec_helpers"' [item("AT_THE_LIMIT"), item("JUST_UNDER")] | map([.age_days, .stale]) == [[80, true], [79, false]]' "$sec_mixed"
check "an old secret is stale, and a new one is not" \
  "$sec_helpers"' [item("OLD_PAT"), item("NEW_TOKEN")] | map([.age_days, .stale]) == [[98, true], [14, false]]' "$sec_mixed"
check "a name the owner listed as not expiring is never stale" \
  "$sec_helpers"' item("NEVER_EXPIRES") | .age_days > 300 and (.stale | not)' "$sec_mixed"
check "a secret without a date is not stale and breaks nothing" \
  "$sec_helpers"' item("NO_DATE") | .age_days == null and (.stale | not)' "$sec_mixed"
check "the warning age comes from the policy" \
  "$sec_helpers"' item("OLD_PAT") | .stale | not' \
  "$(jq -c '.policy.secret_warn_days = 99' "$sec_fixture" | sec_signals)"
check "a snapshot without the settings still warns at 80 days" \
  "$sec_helpers"' .repos[0].secrets.warn_days == 80 and (item("NEVER_EXPIRES") | .stale)' \
  "$(jq -c '.policy |= del(.secret_warn_days, .secret_ignore)' "$sec_fixture" | sec_signals)"
check "secrets are listed oldest first, with names and dates only" \
  '.repos[0].secrets | ([.items[].name] == ["NEVER_EXPIRES", "OLD_PAT", "AT_THE_LIMIT", "JUST_UNDER", "NEW_TOKEN", "NO_DATE"])
     and all(.items[]; keys == ["age_days", "name", "stale", "updated_at"])' "$sec_mixed"
check "a value that somehow reached the snapshot stays out of the digest" \
  '.repos[0] | tojson | contains("hunter2") | not' \
  "$(jq -c '.repos[0].secrets.items[0].value = "hunter2"' "$sec_fixture" | sec_signals)"
check "one stale secret is a finding that names it and says it may have expired" \
  '.repos[0].findings[] | select(.key == "secrets:age") | .auto and .kind == "secrets" and .slug == "secrets-age"
     and .title == "Secrets: OLD_PAT is old enough that it may have expired"
     and .facts == {warn_days: 80, secrets: [{name: "OLD_PAT", updated_at: "2026-07-28T10:58:29Z", age_days: 98}]}' "$sec_one"
check "several stale secrets are one finding that counts them" \
  '[.repos[0].findings[] | select(.key == "secrets:age")] | length == 1
     and .[0].title == "Secrets: 2 secrets are old enough that they may have expired"
     and ([.[0].facts.secrets[].name] == ["OLD_PAT", "AT_THE_LIMIT"])' "$sec_mixed"
check "no stale secret, no finding" "$sec_helpers"' no_finding' "$sec_none_stale"
check "a list that could not be read says so, and is no finding" \
  "$sec_helpers"' (.repos[0].secrets == {status: "unavailable", warn_days: 80, items: []}) and no_finding' "$sec_unavailable"
check "a snapshot without secrets counts as not read" \
  "$sec_helpers"' (.repos[0].secrets.status == "unavailable") and no_finding' \
  "$(jq -c '.repos[0] |= del(.secrets)' "$sec_fixture" | sec_signals)"

sec_plan() {
  jq -c -n -L scripts --argjson d "$(jq -c '.repos[0]' <<<"$1")" --argjson issues "$2" \
    'include "issues"; plan($d; $issues; {}; "2026-11-03"; "https://example.com/kogut")'
}
sec_issue='[{"number": 6, "title": "Secrets: OLD_PAT is old enough that it may have expired", "url": "u6", "key": "secrets:age", "body": "old"}]'
check "the issue's facts give each secret's date and age, and say it goes by age" \
  '.[0] | .action == "open" and .key == "secrets:age" and (.body
     | contains("- `OLD_PAT`: last set on 2026-07-28, 98 days ago\n- GitHub does not say when a secret expires, so this goes by age: from 80 days, a token is old enough that it may have expired.")
       and contains("<!-- kogut-finding: secrets:age -->"))' "$(sec_plan "$sec_one" '[]')"
check "an issue's text never says a secret has expired" \
  '.[0] | [.title, .body] | all(.[]; gsub("may have expired"; "") | test("expired") | not)' "$(sec_plan "$sec_one" '[]')"
check "the issue closes once nothing is stale, saying why" \
  '.[0] | .action == "close" and .number == 6 and (.comment | contains("no secret is old enough that it may have expired"))' \
  "$(sec_plan "$sec_none_stale" "$sec_issue")"
check "the issue stays open when the list could not be read" \
  '.[0] | .action == "keep" and .number == 6' "$(sec_plan "$sec_unavailable" "$sec_issue")"
check "a failed read keeps only the secrets issue open" \
  '.[0] | .action == "close" and .number == 7' \
  "$(sec_plan "$sec_unavailable" '[{"number": 7, "title": "Repository hygiene gaps", "url": "u7", "key": "hygiene", "body": "old"}]')"

sec_digest() { jq -c -f scripts/digest.jq <<<"$1"; }
check "a stale secret makes the digest yellow and names it" \
  '.[0] | .status == "yellow" and (.text | contains("**Old secrets:** `OLD_PAT`, 98 days: old enough that it may have expired.") and (contains("Nothing needs you.") | not))' \
  "$(sec_digest "$sec_one")"
check "several stale secrets read in the plural" \
  '.[0].text | contains("**Old secrets:** `OLD_PAT`, 98 days; `AT_THE_LIMIT`, 80 days: old enough that they may have expired.")' \
  "$(sec_digest "$sec_mixed")"
check "secrets that are fine stay out of the digest" \
  '.[0] | .status == "green" and (.text | contains("ecrets") | not) and (.text | contains("Nothing needs you."))' \
  "$(sec_digest "$sec_none_stale")"
check "a list that could not be read is mentioned, and changes nothing else" \
  '.[0] | .status == "green" and (.text | contains("**Secrets:** could not be read.") and contains("Nothing needs you."))' \
  "$(sec_digest "$sec_unavailable")"

echo
echo "workflows that cannot start"
su_fixture=tests/fixtures/startup.json
su_signals() { KOGUT_NOW=2026-12-08T12:00:00Z jq -c -f scripts/signals.jq; }
su="$(su_signals <"$su_fixture")"
su_unavailable="$(jq -c '.repos[0].startup = {status: "unavailable", runs: {}}' "$su_fixture" | su_signals)"
su_partial="$(jq -c '.repos[0].startup.status = "partial"' "$su_fixture" | su_signals)"
su_helpers='def w($p): .repos[0].ci_startup.workflows[] | select(.path == ".github/workflows/\($p).yml");
  def startup_keys: [.repos[0].findings[] | select(.kind == "ci-startup") | .key];'
su_check() { check "$1" "$su_helpers $2" "${3:-$su}"; }
su_check "a workflow refused on every PR since it last started is read from its runs on every branch" \
  'w("auto-merge") | .streak == 3 and .of_runs == 4 and .since == "2026-12-05T14:53:59Z" and .last_started_at == "2026-12-01T13:31:16Z"
     and .branches == 3 and .events == ["pull_request_target"] and .scope == "repository" and .flagged'
su_check "a skipped or cancelled run says nothing either way, so the latest run is the latest refusal" \
  'w("auto-merge") | .latest_run == {id: 102, event: "pull_request_target", created_at: "2026-12-08T09:59:13Z",
     url: "https://github.com/example/ops/actions/runs/102"}'
su_check "refusals on one PR's branch alone are that PR's business" \
  'w("pr") | .streak == 2 and .branches == 1 and .scope == "branch" and (.flagged | not)'
su_check "refusals on two branches are the repository's, even with no start in the runs read" \
  'w("two") | .scope == "repository" and .flagged and .last_started_at == null'
su_check "a refusal from a fork's own main is one branch's, not the default branch's" \
  '(w("weekly") | .scope == "branch" and (.flagged | not)) and (w("auto-merge") | .flagged)' \
  "$(jq -c '(.repos[0].startup.runs[][] | select(.head_branch == "main")) += {fork: true}' "$su_fixture" | su_signals)"
su_check "a workflow that started after its refusals is not listed" \
  '[.repos[0].ci_startup.workflows[].path] | index(".github/workflows/again.yml") == null'
su_check "one refusal on the default branch is a finding once it is a day old, and not before" \
  '(w("weekly") | .streak == 1 and .flagged) and (w("fresh") | .streak == 1 and .scope == "repository" and (.flagged | not))'
su_check "a dynamic workflow, or one that is not active, is not judged" \
  '[.repos[0].ci_startup.workflows[].id] == [1, 2, 4, 5, 6]'
su_check "each one flagged is a finding with a stable key" \
  'startup_keys == ["ci:startup:.github/workflows/auto-merge.yml", "ci:startup:.github/workflows/weekly.yml", "ci:startup:.github/workflows/two.yml"]
     and (.repos[0].findings[] | select(.key == "ci:startup:.github/workflows/auto-merge.yml")
       | .auto and .title == "CI: Dependabot auto-merge cannot start" and .slug == "ci-startup-github-workflows-auto-merge-yml"
         and .facts.streak == 3 and .facts.events == ["pull_request_target"])'
su_check "nothing is retried or started for it, and it says why" \
  'all(.repos[0].ci_startup.workflows[]; .action == null and (.held | contains("refused the same way")))'
su_check "no branch name reaches the digest" \
  '.repos[0] | tojson | (contains("fix/trigger") or contains("kogut/docs") or contains("broken/file") or contains("feature/a")) | not'
su_check "runs that could not be read judge nothing" \
  '.repos[0].ci_startup == {status: "unavailable", workflows: []} and startup_keys == []' "$su_unavailable"
su_check "a snapshot from before refusals were read counts as not read" \
  '.repos[0].ci_startup.status == "unavailable" and startup_keys == []' \
  "$(jq -c '.repos[0] |= del(.startup)' "$su_fixture" | su_signals)"
su_check "a partial read still judges the workflows it read" \
  '.repos[0].ci_startup.status == "partial" and (startup_keys | length) == 3' "$su_partial"
check "a red workflow whose latest run GitHub refused to start is neither retried nor started by hand, and says why" \
  "$(wf epsilon flaky) | .action == null and (.held | startswith(\"GitHub refused to start its latest run\"))" \
  "$(jq '(.repos[] | select(.name == "epsilon") | .runs["71"][0].conclusion) = "startup_failure"' tests/fixtures/state.json |
    KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq)"

su_plan() {
  jq -c -n -L scripts --argjson d "$(jq -c '.repos[0]' <<<"$1")" --argjson issues "$2" \
    'include "issues"; plan($d; $issues; {}; "2026-12-08"; "https://example.com/kogut")'
}
su_issues='[{"number": 9, "title": "CI: Dependabot auto-merge cannot start", "url": "u9", "key": "ci:startup:.github/workflows/auto-merge.yml", "body": "old"},
  {"number": 10, "title": "CI: Gone cannot start", "url": "u10", "key": "ci:startup:.github/workflows/gone.yml", "body": "old"}]'
check "the issue's facts give the streak, its branches as a count, its events, and why a retry cannot help" \
  '.[] | select(.key == "ci:startup:.github/workflows/auto-merge.yml") | .action == "open" and (.body
     | contains("- Workflow: `Dependabot auto-merge` (`.github/workflows/auto-merge.yml`)\n- Runs in a row that GitHub refused to start, on any branch: 3 of the last 4 (3 branches, from `pull_request_target`)\n- Refused since: 2026-12-05\n- Last run that started: 2026-12-01\n- Latest run: [pull_request_target on 2026-12-08](https://github.com/example/ops/actions/runs/102)\n")
       and contains("a retry is refused the same way"))' "$(su_plan "$su" '[]')"
check "a workflow that starts again closes its issue, and says so" \
  '[.[] | select(.number == 9 or .number == 10) | [.number, .action, .comment]]
     == [[9, "close", "On 2026-12-08 kogut no longer reports this: `.github/workflows/auto-merge.yml` starts again. Closing."],
         [10, "close", "On 2026-12-08 kogut no longer reports this: `.github/workflows/gone.yml` starts again. Closing."]]' \
  "$(su_plan "$(jq -c '.repos[0].startup.runs["1"] |= [{id: 108, event: "pull_request", status: "completed", conclusion: "success",
      created_at: "2026-12-08T11:00:00Z", head_branch: "x", url: "u"}] + .' "$su_fixture" | su_signals)" "$su_issues")"
check "issues stay open while the runs could not be read in full" \
  '[.[] | select(.number == 9 or .number == 10) | .action] == ["keep", "keep"]' "$(su_plan "$su_unavailable" "$su_issues")"
check "and a partial read keeps one whose workflow it did not read" \
  '[.[] | select(.number == 10) | .action] == ["keep"]' "$(su_plan "$su_partial" "$su_issues")"
check "the digest is red and names each workflow that cannot start, with its streak, and only those flagged" \
  '.[0] | .status == "red" and (.text | contains("**Cannot start:**\n- [Dependabot auto-merge](https://github.com/example/ops/actions/runs/102), refused 3 in a row since 2026-12-05\n- [Weekly]")
     and contains("[Two PRs]") and (contains("[PR checks]") or contains("[Fresh]") | not))' "$(jq -c -f scripts/digest.jq <<<"$su")"
check "runs that could not be read are said in the digest, and change nothing" \
  '.[0] | .status == "green" and (.text | contains("**Startup failures:** could not be read.") and contains("Nothing needs you."))' \
  "$(jq -c -f scripts/digest.jq <<<"$su_unavailable")"
check "the summary lists a workflow that cannot start as red" \
  '.status == "red" and (.text | contains("**Red**\n- ops [Dependabot auto-merge](https://github.com/example/ops/actions/runs/102): GitHub refuses to start it, 3 in a row since 2026-12-05\n"))' \
  "$(jq -c --argjson reports "$(jq -c -f scripts/digest.jq <<<"$su")" -f scripts/summary.jq <<<"$su")"

echo
echo "docs that disagree with the code"
dn_text() { jq -cn --arg t "$1" '[{path: "README.md", text: $t}]' | jq -c -f scripts/doc-node.jq; }
dn_requirements='- **Node.js** 24+ (see the guide)
Requires Node ≥ 23.0, the Active LTS line
Building needs Node 22.18 or later and pnpm 10+
Use Node.js 21 and up
Node 20.x
[![Node](https://img.shields.io/badge/node-%3E%3D19.0-brightgreen)](package.json)
[![Node](https://img.shields.io/badge/node-18.14-339933)](https://nodejs.org/)
Node >=14'
dn_mentions='FROM node:26-trixie-slim
npm i -D @types/node@24, and @types/node 24+
node-version: 24
kind node image 1.31+, and a Kubernetes node 1.31+
Needs docker and Node 24 with npm.
We moved from Node 22 to Node 24 in 2026.
node --version    # expect v24.x
[![Node](https://img.shields.io/badge/node-LTS-brightgreen)](./.nvmrc)'
dn_pin='- Node.js 22.12+ (pinned in `.nvmrc`)
- Node.js 24+ (`.node-version` holds the exact one)
- Node.js 22+, or Node 22.18 or later
[![Node](https://img.shields.io/badge/node-26.14-339933)](./.nvmrc)'
check "a floor or a line stated as a requirement is read as its major" \
  '. == [{path: "README.md", node: ([14, 18, 19, 20, 21, 22, 23, 24] | map({major: ., pin: false}))}]' "$(dn_text "$dn_requirements")"
check "a Docker tag, a package, a CI key, a Kubernetes node, prose and a badge without a number state nothing" \
  '. == []' "$(dn_text "$dn_mentions")"
check "a statement on a line that names the pin file speaks for the pin, and each is kept once" \
  '.[0].node == [{major: 22, pin: false}, {major: 22, pin: true}, {major: 24, pin: true}, {major: 26, pin: true}]' "$(dn_text "$dn_pin")"
check "the answer carries no text from the file" \
  'all(.[]; keys == ["node", "path"] and all(.node[]; keys == ["major", "pin"] and (.major | type) == "number" and (.pin | type) == "boolean"))
     and (tojson | contains("Building") or contains("guide") | not)' "$(dn_text "$dn_requirements")"
check "a file that states nothing, or has no text, is left out" \
  '. == []' "$(jq -cn '[{path: "a.md", text: "no runtime here"}, {path: "b.md", text: null}]' | jq -c -f scripts/doc-node.jq)"

dc_fixture=tests/fixtures/docs.json
dc_signals() { KOGUT_NOW=2026-12-08T12:00:00Z jq -c -f scripts/signals.jq; }
dc="$(dc_signals <"$dc_fixture")"
dc_unavailable="$(jq -c '.repos[0].docs = {status: "unavailable", files: [], read: 0, skipped: 0}
  | .repos[0].social_preview = {status: "unavailable"}' "$dc_fixture" | dc_signals)"
dc_clean="$(jq -c '.repos[0].docs.files = [{path: "README.md", node: [{major: 26, pin: true}]}]
  | .repos[0].social_preview.png_at = .repos[0].social_preview.html_at' "$dc_fixture" | dc_signals)"
dc_helpers='def d: .repos[0].docs; def docs_keys: [.repos[0].findings[] | select(.kind | startswith("docs-")) | .key];'
dc_check() { check "$1" "$dc_helpers $2" "${3:-$dc}"; }
dc_check "the pin file's own line, a floor above the pin, and one engines does not allow are stale" \
  'd | .judged and .line == 26 and .pin_file == ".nvmrc" and .read == 5 and .skipped == 1
     and .stale == [{path: "README.md", majors: [24]}, {path: "docs/a.md", majors: [28]}, {path: "docs/c.md", majors: [20]}]'
dc_check "a floor engines allows, on a line that does not name the pin file, is the floor the project supports" \
  '[d.stale[].path] | index("CONTRIBUTING.md") == null'
dc_check "the stale docs are one finding that names the files and the majors, as numbers" \
  '.repos[0].findings[] | select(.key == "docs:node") | .auto and .kind == "docs-node" and .slug == "docs-node"
     and .title == "Docs: 3 files name Node 20, 24 and 28, but .nvmrc pins 26"
     and .facts == {pin_file: ".nvmrc", line: 26, engines: ">=22.18",
       files: [{path: "README.md", majors: [24]}, {path: "docs/a.md", majors: [28]}, {path: "docs/c.md", majors: [20]}]}'
dc_check "one stale file is named in the title" \
  '.repos[0].findings[] | select(.key == "docs:node") | .title == "Docs: README.md names Node 24, but .nvmrc pins 26"' \
  "$(jq -c '.repos[0].docs.files |= map(select(.path | IN("README.md", "CONTRIBUTING.md")))' "$dc_fixture" | dc_signals)"
dc_check "without engines, a floor below the pin is stale too" \
  '[d.stale[].path] == ["README.md", "CONTRIBUTING.md", "docs/a.md", "docs/c.md"]' \
  "$(jq -c '.repos[0].runtime.engines = null' "$dc_fixture" | dc_signals)"
dc_check "an engines kogut cannot read clears a floor below the pin, never the pin file's own line or one above the pin" \
  'd.stale == [{path: "README.md", majors: [24]}, {path: "docs/a.md", majors: [28]}]' \
  "$(jq -c '.repos[0].runtime.engines = "22 - 24"' "$dc_fixture" | dc_signals)"
dc_check "a repository without a pin, or with one that names no fixed line, has nothing to judge" \
  'all(.[]; (.repos[0].docs | .judged and .line == null and .stale == []) and all(.repos[0].findings[]; .key != "docs:node"))' \
  "$(for pin in null '"lts/*"'; do jq -c ".repos[0].runtime.pin = $pin" "$dc_fixture" | dc_signals; done | jq -cs .)"
dc_check "a pin that could not be read judges nothing" \
  'd | (.judged | not) and .stale == []' "$(jq -c '.repos[0].runtime.read_error = true' "$dc_fixture" | dc_signals)"
dc_check "docs that could not be read judge nothing" \
  '(d | .status == "unavailable" and (.judged | not) and .stale == []) and docs_keys == []' "$dc_unavailable"
dc_check "a snapshot from before docs were read counts as not read" \
  '(d | .status == "unavailable" and (.judged | not)) and .repos[0].social_preview.status == "unavailable" and docs_keys == []' \
  "$(jq -c '.repos[0] |= del(.docs, .social_preview)' "$dc_fixture" | dc_signals)"
dc_check "a social preview older than its page is a finding, with both dates" \
  '.repos[0] | (.social_preview == {status: "ok", html_at: "2026-12-08T10:26:36Z", png_at: "2026-11-30T16:07:22Z", stale: true})
     and (.findings[] | select(.key == "docs:social-preview") | .auto and .kind == "docs-social-preview" and .slug == "docs-social-preview"
       and .facts == {html_at: "2026-12-08T10:26:36Z", png_at: "2026-11-30T16:07:22Z"})'
dc_check "an image as new as its page or newer, or a missing file, is no finding" \
  'length == 4 and all(.[]; .repos[0].social_preview.stale == false and all(.repos[0].findings[]; .key != "docs:social-preview"))' \
  "$(for change in '.png_at = .html_at' '.png_at = "2026-12-09T00:00:00Z"' '.png = false' '.html = false'; do
       jq -c ".repos[0].social_preview |= ($change)" "$dc_fixture" | dc_signals; done | jq -cs .)"

dc_plan() {
  jq -c -n -L scripts --argjson d "$(jq -c '.repos[0]' <<<"$1")" --argjson issues "$2" \
    'include "issues"; plan($d; $issues; {}; "2026-12-08"; "https://example.com/kogut")'
}
dc_issues='[{"number": 3, "title": "Docs: README.md names Node 24, but .nvmrc pins 26", "url": "u3", "key": "docs:node", "body": "old"},
  {"number": 4, "title": "Docs: the social preview is older than the page it is rendered from", "url": "u4", "key": "docs:social-preview", "body": "old"}]'
check "the issue's facts give the pin, engines and each file's majors" \
  '.[] | select(.key == "docs:node") | .action == "open" and (.body | contains("- Pin: Node 26 in `.nvmrc`, `engines.node`: `>=22.18`\n- `README.md` states Node 24\n- `docs/a.md` states Node 28\n- `docs/c.md` states Node 20\n"))' \
  "$(dc_plan "$dc" '[]')"
check "the social preview's facts give the last change of each file" \
  '.[] | select(.key == "docs:social-preview") | .action == "open" and (.body | contains("- `.github/assets/social-preview.html` last changed on 2026-12-08\n- `.github/assets/social-preview.png` last changed on 2026-11-30\n"))' \
  "$(dc_plan "$dc" '[]')"
check "once the docs and the image agree, both issues close and say why" \
  '[.[] | [.number, .action, .comment]] == [
     [3, "close", "On 2026-12-08 kogut no longer reports this: the docs state no Node version that the pin and `engines` disagree with. Closing."],
     [4, "close", "On 2026-12-08 kogut no longer reports this: the social preview is as new as the page it is rendered from. Closing."]]' \
  "$(dc_plan "$dc_clean" "$dc_issues")"
check "both stay open while what they rest on could not be read" \
  '[.[] | .action] == ["keep", "keep"]' "$(dc_plan "$dc_unavailable" "$dc_issues")"
check "the digest is yellow and names each stale file with its majors, and the preview's dates" \
  '.[0] | .status == "yellow" and (.text | contains("**Docs:** `README.md` states Node 24; `docs/a.md` states Node 28; `docs/c.md` states Node 20, but `.nvmrc` pins 26.")
     and contains("**Social preview:** the image last changed on 2026-11-30, and the page it is rendered from on 2026-12-08.")
     and (contains("Nothing needs you.") | not))' "$(jq -c -f scripts/digest.jq <<<"$dc")"
check "docs that agree stay out of the digest" \
  '.[0] | .status == "green" and (.text | (contains("Docs") or contains("Social")) | not) and (.text | contains("Nothing needs you."))' \
  "$(jq -c -f scripts/digest.jq <<<"$dc_clean")"
check "docs that could not be read are said in the digest, and change nothing" \
  '.[0] | .status == "green" and (.text | contains("**Docs:** could not be read.") and contains("Nothing needs you."))' \
  "$(jq -c -f scripts/digest.jq <<<"$dc_unavailable")"

echo
echo "progress report"
check "kogut's merges are the PRs the App merged" \
  "$p_repo"' p("alpha") | .kogut.merged == 1' "$progress"
check "kogut's PRs count what happened in the window" \
  "$p_repo"' p("alpha") | .kogut.prs == {opened: 3, merged: 1, closed: 1, open: 1}' "$progress"
check "issues kogut closed are kept apart from the owner's" \
  "$p_repo"' p("alpha") | .kogut.issues == {opened: 2, closed: 1, closed_by_owner: 1, open: 1}' "$progress"
check "comments count from when they were written, commands among them" \
  "$p_repo"' p("alpha") | .kogut.comments == 2 and .kogut.commands == 1' "$progress"
check "the owner's merges split into kogut's fixes, Dependabot's and their own" \
  "$p_repo"' p("alpha") | .owner | {merged, kogut_fixes, dependabot, own} == {merged: 3, kogut_fixes: 1, dependabot: 1, own: 1}' "$progress"
by_automation="$(jq -c '.merged += [{number: 90, title: "chore: bump the image", url: "https://github.com/example/beta/pull/90", state: "MERGED",
    createdAt: "2026-10-28T09:00:00Z", closedAt: "2026-10-28T10:00:00Z", mergedAt: "2026-10-28T10:00:00Z",
    repository: {name: "beta"}, author: {login: "github-actions"}, mergedBy: {login: "github-actions"}}]' tests/fixtures/progress.json)"
check "a PR the repository's own automation merged is counted apart from kogut's and the owner's" \
  "$p_repo"' (p("beta") | .automation.merged == 1 and .kogut.merged == 0 and .owner.merged == 0
       and .links.automation_merged == ["https://github.com/example/beta/pull/90"])
     and p("alpha").automation.merged == 0 and .totals.automation.merged == 1 and .totals.owner.merged == 3' \
  "$(jq -c --arg format json -f scripts/progress.jq <<<"$by_automation")"
check "the report says so, and says nothing of it when there is none" \
  '(.[0] | contains("\n\nThe repositories'"'"' own automation merged 1 PR as github-actions[bot]: beta 1.\n\n| Repository"))
     and (.[1] | contains("own automation") | not)' \
  "$(jq -n --arg a "$(jq -r --arg format markdown -f scripts/progress.jq <<<"$by_automation")" --arg b "$report" '[$a, $b]')"
check "commands under the owner's login count in the window, and only whole commands from the owner" \
  "$p_repo"' p("alpha") | .owner.dependabot_commands == 2 and .links.dependabot_commands == ["o1", "o2"]' "$progress"
check "commands under the owner's login never count as kogut's" \
  "$p_repo"' p("alpha") | .kogut.comments == 2 and .kogut.commands == 1 and (.links.kogut_merged | index("o1") == null)' "$progress"
check "the report does not claim those commands for kogut, or for the owner's own hand" \
  'split("\n") | any(.[]; contains("2 commands to Dependabot went out under the owner'"'"'s login, typed by hand or sent through kogut"))' \
  "$(jq -Rs . <<<"$report")"
no_commands="$(jq 'del(.figures[0].comments[] | select(.by == "example"))' tests/fixtures/progress.json | jq -r --arg format markdown -f scripts/progress.jq)"
check "no commands, no sentence about them" \
  'contains("under the owner") | not' "$(jq -Rs . <<<"$no_commands")"
check "alerts closed in the window and open now are counted by severity" \
  "$p_repo"' p("alpha") | .alerts.fixed == {high: 1, critical: 1} and .alerts.open == {critical: 1, high: 2}' "$progress"
check "the PRs and issues behind the numbers come with their links" \
  "$p_repo"' p("alpha") | .links == {kogut_merged: ["https://github.com/example/alpha/pull/20"], automation_merged: [],
     fix_prs: ["https://github.com/example/alpha/pull/1", "https://github.com/example/alpha/pull/2", "https://github.com/example/alpha/pull/3"],
     issues: ["https://github.com/example/alpha/issues/10", "https://github.com/example/alpha/issues/11"],
     dependabot_commands: ["o1", "o2"]}' "$progress"
check "repositories kogut does not watch stay out, totals included" \
  '[.repos[].name] == ["alpha", "beta"] and .totals.owner.merged == 3 and .totals.kogut.prs.opened == 4' "$progress"
check "the report sums up the window and marks alerts it could not read" \
  'split("\n") | (.[0] == "## kogut progress, 25 Oct 2026 to 1 Nov 2026")
     and any(.[]; startswith("kogut merged 1 Dependabot PR, opened 4 fix PRs (1 merged by the owner, 1 closed unmerged, 2 open now)"))
     and any(.[]; . == "| beta | 0 | 1 (0) | 0 / 0 | 0 | n/a | n/a | 0 (0) |")' "$(jq -Rs . <<<"$report")"

echo
echo "dismissing alerts"
# The argument is a jq expression for the input, built from these alerts, and
# the variables override what is asked for. Single-quoted, so the shell leaves
# the braces alone.
dismissal() {
  jq -cn 'def alert($n; $severity; $package; $manifest):
            {number: $n, severity: $severity, package: $package, manifest: $manifest, url: "https://example/a/\($n)"};
          def items: [alert(7; "medium"; "qs"; "app/package-lock.json"), alert(3; "low"; "qs"; "app/package-lock.json"),
            alert(9; "high"; "qs"; "package-lock.json"), alert(11; "medium"; "ms"; "app/package-lock.json"),
            alert(12; "high"; "size"; "app/package-lock.json"), alert(13; "low"; "size"; "app/package-lock.json"),
            alert(14; "critical"; "bad"; "app/package-lock.json"), alert(15; "low"; "bad"; "app/package-lock.json")];
          def input: {alerts: {status: "ok", items: items}, dependabot_prs: []};
          '"${1:-input}" |
    jq -c --arg package "${package:-qs}" --arg manifest "${manifest:-app/package-lock.json}" \
      --arg reason "${reason-tolerable_risk}" --arg comment "${comment-build time only}" \
      --argjson severe "${severe:-false}" -f scripts/dismiss.jq
}
check "only that package in that manifest is dismissed, in order" \
  '.alerts == [{number: 3, severity: "low", url: "https://example/a/3"}, {number: 7, severity: "medium", url: "https://example/a/7"}]' "$(dismissal)"
check "the same package in the root manifest is its own set" \
  '[.alerts[].number] == [9]' "$(manifest=package-lock.json severe=true dismissal)"
check "a package with no open alert there is refused" \
  '.refusal == "no open alert for nope in app/package-lock.json"' "$(package=nope dismissal)"
check "a manifest with no alert for the package is refused" \
  '.refusal | startswith("no open alert")' "$(package=ms manifest=package-lock.json dismissal)"
check "a critical alert is never dismissed, whatever comes with it" \
  '.refusal | contains("a critical alert is never dismissed")' "$(package=bad severe=true dismissal)"
check "a high alert needs --severe" \
  '.refusal | endswith("pass --severe")' "$(package=size dismissal)"
check "--severe takes the package's lower alerts with the high one" \
  '[.alerts[].number] == [12, 13]' "$(package=size severe=true dismissal)"
check "--severe with no high alert is refused, so the prompt says what is there" \
  '.refusal | endswith("drop --severe")' "$(severe=true dismissal)"
check "an open Dependabot PR that fixes the package in that directory holds it" \
  '.refusal == "#5, #6 fixes qs in /app: the fix is on the way"' \
  "$(dismissal 'input + {dependabot_prs: [{number: 5, directory: "/app", fixes: [{package: "qs"}]},
                                          {number: 6, directory: "/app", fixes: [{package: "ms"}, {package: "qs"}]}]}')"
check "a PR in another directory or for another package does not" \
  '[.alerts[].number] == [3, 7]' \
  "$(dismissal 'input + {dependabot_prs: [{number: 5, directory: "/", fixes: [{package: "qs"}]},
                                          {number: 6, directory: "/app", fixes: [{package: "ms"}]},
                                          {number: 8, directory: null, fixes: []}]}')"
check "a fix for the root manifest holds the root manifest" \
  '.refusal | startswith("#5 fixes qs in /:")' \
  "$(manifest=package-lock.json severe=true dismissal 'input + {dependabot_prs: [{number: 5, directory: "/", fixes: [{package: "qs"}]}]}')"
check "only GitHub's reasons are accepted" \
  '.refusal | startswith("the reason must be one of tolerable_risk, not_used, inaccurate, no_bandwidth, fix_started")' "$(reason=because dismissal)"
check "a reason is required" \
  '.refusal | startswith("the reason must be one of")' "$(reason='' dismissal)"
check "a comment is required" \
  '.refusal | startswith("the comment is required")' "$(comment='' dismissal)"
check "blanks are not a comment" \
  '.refusal | startswith("the comment is required")' "$(comment='   ' dismissal)"
check "a comment of 280 characters passes" \
  '.alerts != null' "$(comment="$(printf 'x%.0s' $(seq 1 280))" dismissal)"
check "a comment of 281 characters does not" \
  '.refusal == "the comment has 281 characters, and GitHub takes 280"' "$(comment="$(printf 'x%.0s' $(seq 1 281))" dismissal)"
check "nothing is dismissed when the alerts could not be read" \
  '.refusal == "its alerts could not be read: unavailable"' "$(dismissal '{alerts: {status: "unavailable", items: []}}')"
check "nothing is dismissed when the repository could not be read" \
  '.refusal == "the repository could not be read: boom"' "$(dismissal '{error: "boom"}')"
check "once the critical and high alerts are gone, so is the finding its issue tracks" \
  '[.repos[] | select(.name == "alpha") | .findings[] | select(.key == "alerts")] == []' \
  "$(jq '.repos |= map(if .alerts then .alerts.items |= map(select(.severity | IN("critical", "high") | not)) else . end)' tests/fixtures/state.json |
    KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq)"

echo "daily digest"
# Each argument is a jq expression for the digest's repositories, built from a
# quiet repository and one PR. Single-quoted, so the shell leaves the braces alone.
digest_of() {
  jq -cn 'def quiet: {name: "r", url: "https://example/r", ci_failing: [], dependabot_prs: [], kogut_prs: [],
            tasks: [], other_prs: [], workflows_disabled: [], hygiene_issues: []};
          def one: {number: 1, url: "https://example/1", title: "chore: a title someone wrote", semver: "patch"};
          def run($path): {name: "Nightly", path: $path, failing_streak: 4, latest_run: {url: "https://example/run"}};
          {repos: ['"$1"']}' | jq -c -f scripts/digest.jq
}
check "a quiet repository is green and says so" \
  '.[0] | .status == "green" and (.text | contains("Nothing needs you."))' "$(digest_of 'quiet')"
check "PRs in cooldown alone stay green and are only counted" \
  '.[0] | .status == "green" and (.text | contains("Nothing needs you.") and contains("**In cooldown:** 1 PR"))' \
  "$(digest_of 'quiet + {dependabot_prs: [one + {ready_to_merge: false, blockers: ["younger than the 3-day cooldown"]}]}')"
check "a ready PR waits for a run, and a major says so" \
  '.[0] | .status == "yellow" and (.text | contains("**Ready to merge:** [#1](https://example/1) (major)") and (contains("Nothing needs you.") | not))' \
  "$(digest_of 'quiet + {dependabot_prs: [one + {semver: "major", ready_to_merge: true, blockers: []}]}')"
check "a PR held by more than the cooldown is stuck, with its reasons" \
  '.[0] | .status == "yellow" and (.text | contains("- [#1](https://example/1): checks are red; younger than the 3-day cooldown"))' \
  "$(digest_of 'quiet + {dependabot_prs: [one + {ready_to_merge: false, blockers: ["checks are red", "younger than the 3-day cooldown"]}]}')"
check "a red default branch is red" \
  '.[0] | .status == "red" and (.text | contains("[Nightly](https://example/run), 4 in a row"))' \
  "$(digest_of 'quiet + {ci_failing: [run(".github/workflows/n.yml")]}')"
check "a red run of Dependabot's own is not the repository's CI" \
  '.[0] | .status == "green" and (.text | contains("CI red") | not)' \
  "$(digest_of 'quiet + {ci_failing: [run("dynamic/dependabot/dependabot-updates")]}')"
check "a high alert is red, and medium alerts alone are not" \
  '.[0].status == "red" and .[1].status == "green" and (.[0].text | contains("[2 high, 1 low](https://example/r/security/dependabot)"))' \
  "$(digest_of '(quiet + {alerts: {by_severity: {low: 1, high: 2}}}), (quiet + {alerts: {by_severity: {medium: 3}}})')"
check "a stale PR of the owner's shows, and a draft is marked" \
  '.[0] | .status == "yellow" and (.text | contains("- [#1](https://example/1) (draft), 14 days old"))' \
  "$(digest_of 'quiet + {other_prs: [one + {stale: true, draft: true, age_days: 14}]}')"
check "kogut's own issues do not count as tasks waiting" \
  '.[0] | .status == "green"' "$(digest_of 'quiet + {tasks: [one + {auto: true, needs: "start"}]}')"
check "a repository that could not be read says why" \
  '.[0] | .status == "yellow" and .text == "Could not read this repository: boom"' "$(digest_of '{name: "r", error: "boom"}')"
check "no PR title reaches a channel" \
  'all(.[]; .text | contains("a title someone wrote") | not)' \
  "$(digest_of 'quiet + {dependabot_prs: [one + {ready_to_merge: true, blockers: []}, one + {ready_to_merge: false, blockers: ["checks are red"]}],
                 kogut_prs: [one + {needs: "review"}], tasks: [one + {auto: false, needs: "start"}],
                 other_prs: [one + {stale: true, draft: false, age_days: 9}]}')"

echo
echo "why a workflow is red"
cause_of() { jq -c -f scripts/causes.jq <<<"$1"; }
check "a token GitHub refused reads as credentials" \
  '. == {kind: "credentials", signature: "github-bad-credentials"}' \
  "$(cause_of '{"jobs": [{"errors": ["Bad credentials - https://docs.github.com/rest"], "log": null}]}')"
check "an emulator that never booted reads as infra" \
  '. == {kind: "infra", signature: "android-emulator-boot-timeout"}' \
  "$(cause_of '{"jobs": [{"errors": ["Timeout waiting for emulator to boot."], "log": null}]}')"
check "a corrupt SDK download reads as infra, from the log" \
  '. == {kind: "infra", signature: "android-sdk-corrupt-download"}' \
  "$(cause_of '{"jobs": [{"errors": ["Process completed with exit code 1."], "log": "Warning: An error occurred while preparing SDK package Google APIs Intel x86_64 Atom System Image: Error reading Zip content from a SeekableByteChannel.\n"}]}')"
check "an image missing from the kind node reads as infra" \
  '. == {kind: "infra", signature: "kind-image-not-loaded"}' \
  "$(cause_of '{"jobs": [{"errors": ["ghcr.io/akogut/ephemeral-k8s-test-envs/aggregator:e69fac1 is not in the image store of preview-control-plane"], "log": null}]}')"
check "a registry refusing a pull reads as external" \
  '. == {kind: "external", signature: "registry-pull-refused"}' \
  "$(cause_of '{"jobs": [{"errors": [], "log": "docker: Error response from daemon: unauthorized: access to the requested resource is not authorized\n"}]}')"
check "the live platform not answering reads as external" \
  '. == {kind: "external", signature: "live-platform-not-ready"}' \
  "$(cause_of '{"jobs": [{"errors": [], "log": "Error: Restful Booker Platform is not ready after 29 attempts within 90000 ms\n"}]}')"
check "anything else is unknown, with no signature" \
  '. == {kind: "unknown", signature: null}' \
  "$(cause_of '{"jobs": [{"errors": ["Process completed with exit code 1."], "log": "BUILD FAILED in 12m 44s\n"}]}')"
check "a run with no failed jobs, or no jobs at all, is unknown" \
  '. == [{kind: "unknown", signature: null}, {kind: "unknown", signature: null}]' \
  "$(jq -cs . <<<"$(cause_of '{"jobs": []}') $(cause_of '{}')")"
check "a test suite saying Bad credentials is not a refused token" \
  'all(.[]; . == {kind: "unknown", signature: null})' \
  "$(jq -cs . <<<"$(cause_of '{"jobs": [{"errors": [], "log": "Bad credentials - https://docs.github.com/rest\n"}]}') $(cause_of '{"jobs": [{"errors": ["expected reason to equal Bad credentials - https://docs.github.com/rest"], "log": null}]}')")"
check "a log line alone cannot claim an annotation's signature, and an error line needs the whole message" \
  'all(.[]; . == {kind: "unknown", signature: null})' \
  "$(jq -cs . <<<"$(cause_of '{"jobs": [{"errors": [], "log": "Timeout waiting for emulator to boot.\n"}]}') $(cause_of '{"jobs": [{"errors": ["Timeout waiting for emulator to boot. Retried later"], "log": null}]}')")"
check "one job with an unexplained failure leaves the whole run unknown" \
  '. == {kind: "unknown", signature: null}' \
  "$(cause_of '{"jobs": [{"errors": ["Timeout waiting for emulator to boot."], "log": null}, {"errors": [], "log": "BUILD FAILED\n"}]}')"
check "a job that was not read leaves the whole run unknown" \
  '. == {kind: "unknown", signature: null}' \
  "$(cause_of '{"jobs": [{"errors": ["Timeout waiting for emulator to boot."], "log": null}, {"errors": [], "log": null}]}')"
check "a release token its own workflow found refused reads as credentials" \
  '. == {kind: "credentials", signature: "release-token-rejected"}' \
  "$(cause_of '{"jobs": [{"errors": ["Process completed with exit code 1.", "GitHub answered 401. No version pull request can open until it is rotated: gh secret set RELEASE_PAT"], "log": null}]}')"
check "the same check answering anything but 401 says nothing about the token" \
  '. == {kind: "unknown", signature: null}' \
  "$(cause_of '{"jobs": [{"errors": ["GitHub answered 503. No version pull request can open until it is rotated: gh secret set RELEASE_PAT"], "log": null}]}')"
check "a refused token outranks every other job" \
  '. == {kind: "credentials", signature: "github-bad-credentials"}' \
  "$(cause_of '{"jobs": [{"errors": [], "log": "BUILD FAILED\n"}, {"errors": ["Bad credentials - https://docs.github.com/rest"], "log": null}]}')"
check "infra next to an outage reads as the outage, and all infra stays infra" \
  '.[0].kind == "external" and .[1] == {kind: "infra", signature: "android-emulator-boot-timeout"}' \
  "$(jq -cs . <<<"$(cause_of '{"jobs": [{"errors": ["Timeout waiting for emulator to boot."], "log": null}, {"errors": [], "log": "Restful Booker Platform is not ready after 29 attempts\n"}]}') $(cause_of '{"jobs": [{"errors": ["Timeout waiting for emulator to boot."], "log": null}, {"errors": ["Timeout waiting for emulator to boot."], "log": null}]}')")"
check "a 5xx from Gradle's download server reads as external" \
  '. == {kind: "external", signature: "gradle-download-5xx"}' \
  "$(cause_of '{"jobs": [{"errors": ["Exception in thread \"main\" java.io.IOException: Server returned HTTP response code: 504 for URL: https://services.gradle.org/distributions/gradle-9.3.1-bin.zip"], "log": null}]}')"
check "a 5xx on a tool download reads as external, with or without the prefix" \
  'all(.[]; . == {kind: "external", signature: "tool-download-5xx"})' \
  "$(jq -cs . <<<"$(cause_of '{"jobs": [{"errors": ["Error: Unexpected HTTP response: 504"], "log": null}]}') $(cause_of '{"jobs": [{"errors": ["Unexpected HTTP response: 503"], "log": null}]}')")"
check "a download refused with a 4xx is not an outage" \
  'all(.[]; . == {kind: "unknown", signature: null})' \
  "$(jq -cs . <<<"$(cause_of '{"jobs": [{"errors": ["Error: Unexpected HTTP response: 404"], "log": null}]}') $(cause_of '{"jobs": [{"errors": ["Exception in thread \"main\" java.io.IOException: Server returned HTTP response code: 403 for URL: https://services.gradle.org/distributions/gradle-9.3.1-bin.zip"], "log": null}]}')")"
maven_head="               > Could not HEAD 'https://repo.maven.apache.org/maven2/org/jetbrains/kotlin/jvm/org.jetbrains.kotlin.jvm.gradle.plugin/2.2.0/org.jetbrains.kotlin.jvm.gradle.plugin-2.2.0.jar'. Received status code"
# gradle_job <the line that names the cause> [<text before the failure>] [<text after it>]
gradle_job() {
  jq -nc --arg cause "$1" --arg before "${2:-}" --arg after "${3:-}" '{jobs: [{errors: ["Process completed with exit code 1."],
    log: "\($before)\nFAILURE: Build failed with an exception.\n\n* What went wrong:\nCould not determine the dependencies of task \u0027:app:mergeReleaseNativeLibs\u0027.\n\($cause)\n\n* Try:\n> Run with --scan to get full insights.\n\nBUILD FAILED in 44s\n\($after)\n"}]}'
}
check "a 429 from Maven Central that fails a Gradle build reads as external, from the log" \
  '. == {kind: "external", signature: "maven-central-429"}' \
  "$(cause_of "$(gradle_job "$maven_head 429 from server: Too Many Requests")")"
check "Maven Central answering 404, or a 429 outside the failure Gradle reports, is not an outage" \
  'length == 3 and all(.[]; . == {kind: "unknown", signature: null})' \
  "$(jq -cs . <<<"$(cause_of "$(gradle_job "$maven_head 404 from server: Not Found")") $(cause_of "$(gradle_job '> Compilation failed' "$maven_head 429 from server: Too Many Requests")") $(cause_of "$(gradle_job '> Compilation failed' '' "$maven_head 429 from server: Too Many Requests")")")"
check "a 5xx from GitHub's API reads as external, from the log" \
  '. == {kind: "external", signature: "github-api-5xx"}' \
  "$(cause_of '{"jobs": [{"errors": ["Process completed with exit code 1."], "log": "2026-12-07T20:28:41.1Z GET https://api.github.com/repos/AKogut/ephemeral-k8s-test-envs/actions/runs/45208121833/jobs?per_page=100 failed: 502 {\n  \"message\": \"Server Error\"\n}\n"}]}')"
check "GitHub's API answering 4xx, or the words in an annotation, is not an outage" \
  'length == 2 and all(.[]; . == {kind: "unknown", signature: null})' \
  "$(jq -cs . <<<"$(cause_of '{"jobs": [{"errors": [], "log": "GET https://api.github.com/repos/AKogut/ephemeral-k8s-test-envs/actions/runs/1/jobs failed: 404 {\n"}]}') $(cause_of '{"jobs": [{"errors": ["GET https://api.github.com/repos/AKogut/ephemeral-k8s-test-envs/actions/runs/1/jobs failed: 502 {"], "log": null}]}')")"
check "a kind download that fails its checksum reads as external, from the log" \
  'all(.[]; . == {kind: "external", signature: "kind-download-corrupt"})' \
  "$(jq -cs . <<<"$(cause_of '{"jobs": [{"errors": [], "log": "sha256sum: WARNING: 1 computed checksum did NOT match\nkind-linux-amd64: FAILED\n"}]}') $(cause_of '{"jobs": [{"errors": [], "log": "sha256sum: '"'"'standard input'"'"': no properly formatted checksum lines found\n"}]}')")"
# xcodebuild prints destinations as { a, b }, which bash 3.2 brace-expands
# inside "$(...)" even within single quotes, so these inputs are set outside one.
sim_lost='{"jobs": [{"errors": ["Process completed with exit code 70."], "log": "[2026-11-19 11:08:21 +0000] Status=4294967295, isTerminal=YES, Elapsed=02:11.\n\tFinished\n\n##[group]Run npm run ios:test\nxcodebuild: error: Unable to find a device matching the provided destination specifier:\n\t\t{ platform:iOS Simulator, id:A3D77CD3-CFC6-4299-9E39-0DEA239429FA }\n\n\tThe requested device could not be found because no available devices matched the request.\n"}]}'
sim_missing='{"jobs": [{"errors": [], "log": "xcodebuild: error: Unable to find a device matching the provided destination specifier:\n\t\t{ platform:iOS Simulator, id:A3D77CD3-CFC6-4299-9E39-0DEA239429FA }\n"}]}'
sim_by_name='{"jobs": [{"errors": [], "log": "Status=4294967295, isTerminal=YES, Elapsed=02:11.\nxcodebuild: error: Unable to find a device matching the provided destination specifier:\n\t\t{ platform:iOS Simulator, OS:26.5, name:iPhone 99 }\n"}]}'
sim_boot_only='{"jobs": [{"errors": [], "log": "Status=4294967295, isTerminal=YES, Elapsed=02:11.\nTest Suite All tests failed\n"}]}'
check "a simulator that failed to boot and then vanished reads as infra, from the log" \
  '. == {kind: "infra", signature: "ios-simulator-boot-failed"}' \
  "$(cause_of "$sim_lost")"
check "a missing simulator without a failed boot, by name, or a failed boot alone is unknown" \
  'length == 3 and all(.[]; . == {kind: "unknown", signature: null})' \
  "$(jq -cs . <<<"$(cause_of "$sim_missing") $(cause_of "$sim_by_name") $(cause_of "$sim_boot_only")")"
check "a Pages deploy that cannot find its own artifact reads as infra, next to the generic error" \
  '. == {kind: "infra", signature: "pages-artifact-missing"}' \
  "$(cause_of '{"jobs": [{"errors": ["Fetching artifact metadata failed. Is githubstatus.com reporting issues with API requests, Pages, or Actions? Please re-run the deployment at a later time.", "Error: No artifacts named \"github-pages\" were found for this workflow run. Ensure artifacts are uploaded with actions/upload-artifact@v4 or later."], "log": null}]}')"
check "a retried Pages deploy that finds two artifacts reads as infra" \
  '. == {kind: "infra", signature: "pages-artifact-duplicate"}' \
  "$(cause_of '{"jobs": [{"errors": ["Error: Multiple artifacts named \"github-pages\" were unexpectedly found for this workflow run. Artifact count is 2."], "log": null}]}')"
check "the generic deploy error alone, or the Pages words in a log, are unknown" \
  'length == 2 and all(.[]; . == {kind: "unknown", signature: null})' \
  "$(jq -cs . <<<"$(cause_of '{"jobs": [{"errors": ["Fetching artifact metadata failed. Is githubstatus.com reporting issues with API requests, Pages, or Actions? Please re-run the deployment at a later time."], "log": null}]}') $(cause_of '{"jobs": [{"errors": [], "log": "Error: No artifacts named \"github-pages\" were found for this workflow run. Ensure artifacts are uploaded with actions/upload-artifact@v4 or later.\n"}]}')")"
dependabot_log() { printf 'updater | INFO Results:\nDependabot encountered %s error(s) during execution, please check the logs for more details.\n+------+------+\n| Type | Details |\n+------+------+\n%b' "$1" "$2"; }
cant_update='| security_update_not_possible | {                |\n|                              |   "dependency-name": "glob" |\n'
other_error='| dependency_file_not_resolvable | {              |\n'
dep_job() { jq -cn --arg log "$1" '{jobs: [{errors: ["Dependabot encountered an error performing the update"], log: $log}]}'; }
check "a security update Dependabot cannot make is read from its table of errors" \
  '. == {kind: "dependabot", signature: "security-update-not-possible", packages: ["glob"]}' \
  "$(cause_of "$(dep_job "$(dependabot_log "'1'" "$cant_update")")")"
# A group's update: two rows of the table, a name npm would not publish, and a
# dependency-name line that comes before the table and so is not the table's.
group_cant='| security_update_not_possible | {                |\n|                              |   "dependency-name": "css-what", |\n| security_update_not_possible | {                |\n|                              |   "dependency-name": "@scope/nth-check" |\n|                              |   "dependency-name": "bad $(name)" |\n'
check "a group's table gives the plain names in its rows, each once, and no name from outside the table" \
  '. == {kind: "dependabot", signature: "security-update-not-possible", packages: ["@scope/nth-check", "css-what"]}' \
  "$(cause_of "$(dep_job "$(printf '%b' 'x\n|  |   "dependency-name": "before" |\nupdater | done\n')$(dependabot_log "'2'" "$group_cant$cant_update" | sed 's/"glob"/"css-what"/')")")"
check "a table without a dependency-name row gives no packages" \
  '. == {kind: "dependabot", signature: "security-update-not-possible", packages: []}' \
  "$(cause_of "$(dep_job "$(dependabot_log "'1'" '| security_update_not_possible | {} |\n')")")"
check "another error in that table, or the same words outside it, keeps the run unknown" \
  '. == [{kind: "unknown", signature: null}, {kind: "unknown", signature: null}]' \
  "$(jq -cs . <<<"$(cause_of "$(dep_job "$(dependabot_log "'2'" "$cant_update$other_error")")") $(cause_of "$(dep_job "$(printf '%b' "$cant_update")")")")"
check "the answer carries no text from the log" \
  'keys == ["kind", "signature"]' \
  "$(cause_of '{"jobs": [{"errors": ["Bad credentials - https://docs.github.com/rest"], "log": "something secret\n"}]}')"

ci_causes="$(KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq tests/fixtures/ci-causes.json)"
c_helpers='def w($r; $n): .repos[] | select(.name == $r) | .ci_failing[] | select(.name == $n);'
c_check() { check "$1" "$c_helpers $2" "$ci_causes"; }
c_check "infra past the streak is retried, and says why" \
  'w("settled"; "infra-past-streak") | .failing_streak == 4
     and .action == {name: "rerun", reason: "failed on infrastructure (android-emulator-boot-timeout), which a retry can clear"}
     and .held == null and .cause.kind == "infra"'
c_check "infra stops at the limit, so it cannot loop" \
  '[w("settled"; "infra-below-limit", "infra-at-limit") | .action.name] == ["rerun", null]'
c_check "infra is still retried once per run" \
  'w("settled"; "infra-retried") | .failing_streak == 4 and .action == null'
c_check "a short streak of infra reads like any other first retry" \
  'w("settled"; "infra-short") | .action == {name: "rerun", reason: "failed on the current head and not retried yet"}'
c_check "unknown and external do not pass the streak, and a snapshot without a cause is unknown" \
  '[w("settled"; "unknown-past-streak", "no-cause-past-streak", "external-past-streak") | .action] == [null, null, null]
     and (w("settled"; "no-cause-past-streak") | .cause == {kind: "unknown", signature: null})'
c_check "up to two failures in a row get the first retry whatever the cause" \
  'w("settled"; "unknown-two") | .failing_streak == 2 and .action.name == "rerun"'
c_check "an outage still gets the ordinary first retry" \
  'w("settled"; "external-short") | .action.name == "rerun" and .cause.signature == "live-platform-not-ready"'
c_check "a refused token is never retried or started, and says so" \
  '[w("settled"; "credentials-short", "credentials-past-streak", "credentials-older-commit")
     | .action == null and (.held | contains("a retry cannot fix that"))] == [true, true, true]'
check "an update Dependabot cannot make is never retried or started, and says so" \
  '[.repos[] | select(.name == "settled") | .ci_failing[] | select(.name | IN("credentials-short", "credentials-older-commit"))
     | .action == null and (.held | contains("a fix that lifts the package"))] == [true, true]' \
  "$(jq '(.repos[] | select(.name == "settled") | .workflows[] | select(.cause.kind == "credentials") | .cause) = {kind: "dependabot", signature: "security-update-not-possible"}' tests/fixtures/ci-causes.json |
    KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq)"
c_check "a schedule that can cancel a run holds back a dispatch while the head is young" \
  'w("fresh"; "cron-cancel") | .action == null and (.held | contains("cancel-in-progress"))'
c_check "a day on the default branch lifts that hold" \
  'w("settled"; "cron-cancel-older-commit") | .action.name == "dispatch" and .held == null'
c_check "without a date on the head, the hold stays" \
  '(w("undated"; "cron-cancel") | .action == null and .held != null) and (w("undated"; "plain") | .action.name == "dispatch")'
c_check "a cron alone, cancel-in-progress alone, or neither does not hold a dispatch" \
  '[w("fresh"; "cron-only", "cancel-only", "plain") | .action.name] == ["dispatch", "dispatch", "dispatch"]'
c_check "the hold is about dispatch: a retry on the head goes on, and a workflow that cannot start says nothing" \
  '(w("fresh"; "cron-cancel-on-head") | .action.name == "rerun" and .held == null)
     and (w("fresh"; "cron-cancel-not-startable") | .action == null and .held == null)'
c_check "a failed Pages deploy is started afresh, never retried, and says why" \
  'w("settled"; "pages-missing") | .action == {name: "dispatch", reason: "a Pages deploy failed (pages-artifact-missing), and only a fresh run can deploy: a retry adds a second artifact of the same name"}
     and .held == null'
c_check "a retry kogut made already does not use up the fresh run" \
  'w("settled"; "pages-retried") | .action.name == "dispatch" and (.action.reason | contains("pages-artifact-duplicate"))'
c_check "a Pages deploy is started once per head, and one that cannot be started waits" \
  '[w("settled"; "pages-dispatched", "pages-not-startable") | .action] == [null, null]'
c_check "a workflow that deploys to Pages and fails on its head is started afresh, never retried" \
  'w("settled"; "pages-on-head") | .action == {name: "dispatch", reason: "it deploys to Pages, so only a fresh run can deploy: a retry runs its Pages jobs again, which adds a second artifact of the same name"}
     and .held == null'
c_check "a Pages workflow without workflow_dispatch gets nothing, and says why" \
  '[w("settled"; "pages-on-head-not-startable", "pages-not-startable")
     | .action == null and (.held | contains("Pages") and contains("no workflow_dispatch"))] == [true, true]'
c_check "a workflow that does not deploy to Pages, or a snapshot from before the flag, is still retried on its head" \
  '[w("settled"; "not-pages-on-head", "infra-short") | .action.name] == ["rerun", "rerun"]'
c_check "a schedule that can cancel a run holds back a Pages workflow's fresh run too" \
  'w("fresh"; "pages-cron-cancel") | .action == null and (.held | contains("cancel-in-progress"))'
c_check "a workflow whose file could not be read is neither retried on its head nor started, and says why" \
  '[w("settled"; "unread-on-head", "unread-older-commit")
     | .action == null and (.held | startswith("its workflow file could not be read on the default branch")
       and contains("deploys to Pages"))] == [true, true]'
c_check "a refused token still says so first when the file could not be read either" \
  'w("settled"; "unread-credentials") | .action == null and (.held | contains("a retry cannot fix that"))'
c_check "a workflow with no file, as GitHub's own are, or one read whole, is retried on its head as before" \
  '[w("settled"; "missing-on-head", "read-on-head") | .action.name, .held] == ["rerun", null, "rerun", null]'
check "a snapshot from before the file was recorded judges as it did" \
  '[.repos[] | select(.name == "settled") | .ci_failing[] | select(.name | IN("unread-on-head", "unread-older-commit"))
     | {action: .action.name, held}] == [{action: "rerun", held: null}, {action: null, held: null}]' \
  "$(jq '(.repos[].workflows[] | select(.file == "unread")) |= del(.file)' tests/fixtures/ci-causes.json |
    KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq)"
check "the digest names a known cause next to a red workflow, and only a known one" \
  '(.[0].text | contains("[Nightly](https://example/run), 4 in a row: credentials (github-bad-credentials)"))
     and (.[1].text | contains("[Nightly](https://example/run), 4 in a row") and (contains("unknown") | not))' \
  "$(digest_of '(quiet + {ci_failing: [run(".github/workflows/n.yml") + {cause: {kind: "credentials", signature: "github-bad-credentials"}}]}),
                (quiet + {ci_failing: [run(".github/workflows/n.yml") + {cause: {kind: "unknown", signature: null}}]})')"

echo
echo "auto-merge"
am_fixture=tests/fixtures/auto-merge.json
am="$(KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq "$am_fixture")"
am_helpers='def am($n): .repos[] | select(.name == "clean") | .dependabot_prs[] | select(.number == $n) | .auto_merge;
  def why($n; $text): any(am($n).why[]; contains($text));'
am_check() { check "$1" "$am_helpers $2" "$am"; }
am_check "a green deps-dev patch past the cooldown is eligible" 'am(1) == {eligible: true, why: []}'
am_check "a group of deps-dev patches is eligible" 'am(2).eligible'
am_check "a production update is not, by the title or by the metadata" \
  '(am(3).eligible | not) and why(3; "title does not say deps-dev") and why(3; "not direct:development")'
am_check "a deps-dev title does not outweigh the metadata" \
  'am(4) | (.eligible | not) and .why == ["the metadata names a dependency that is not direct:development"]'
am_check "the metadata does not outweigh the title" \
  'am(5) | (.eligible | not) and .why == ["the title does not say deps-dev"]'
am_check "an indirect dependency is not a dev dependency" \
  'am(6) | (.eligible | not) and .why == ["the metadata names a dependency that is not direct:development"]'
am_check "a minor is not a patch" '(am(7).eligible | not) and why(7; "a minor update, not a patch")'
am_check "a title that says patch does not outweigh the metadata" \
  'am(8) | (.eligible | not) and .why == ["the metadata does not call every update a semver patch"]'
am_check "a security update, which leaves out update-type, is not eligible" \
  'am(9) | (.eligible | not) and .why == ["the metadata does not call every update a semver patch"]'
am_check "one minor in a group keeps the group out" 'why(10; "does not call every update a semver patch") and (am(10).eligible | not)'
am_check "one production update in a group keeps the group out" 'why(11; "not direct:development") and (am(11).eligible | not)'
am_check "a head commit by someone else keeps the PR out" \
  'am(12) | (.eligible | not) and .why == ["the head commit is not only Dependabot'"'"'s"]'
am_check "so does a co-author" '(am(13).eligible | not) and why(13; "not only Dependabot")'
am_check "unknown authors count as someone else" '(am(14).eligible | not) and why(14; "not only Dependabot")'
am_check "a commit message that was not read keeps the PR out" \
  'am(15) | (.eligible | not) and .why == ["the head commit'"'"'s Dependabot metadata cannot be read"]'
am_check "a PR younger than the cooldown waits" \
  'am(16) | (.eligible | not) and .why == ["1 day old, and this tier waits the full 3-day cooldown"]'
am_check "a fix for a high alert skips the cooldown in the gate, but not here" \
  '(.repos[] | select(.name == "clean") | .dependabot_prs[] | select(.number == 17) | .ready_to_merge)
   and (am(17) | (.eligible | not) and .why == ["1 day old, and this tier waits the full 3-day cooldown"])'
am_check "a second block quoted in the message reads as nothing" 'why(18; "metadata cannot be read") and (am(18).eligible | not)'
am_check "a block with text after it reads as nothing" 'why(19; "metadata cannot be read") and (am(19).eligible | not)'
am_check "a block without its opening line reads as nothing, first or further down" \
  'why(20; "metadata cannot be read") and (am(20).eligible | not) and why(33; "metadata cannot be read") and (am(33).eligible | not)'
am_check "a block without its closing line reads as nothing" 'why(21; "metadata cannot be read") and (am(21).eligible | not)'
am_check "a field kogut does not know reads as nothing" 'why(22; "metadata cannot be read") and (am(22).eligible | not)'
am_check "an empty block reads as nothing" 'why(23; "metadata cannot be read") and (am(23).eligible | not)'
am_check "a block that opens without a name reads as nothing" \
  'why(31; "metadata cannot be read") and why(32; "metadata cannot be read")'
am_check "a major is out" '(am(24).eligible | not) and why(24; "a major update, not a patch")'
am_check "red checks keep a PR out, with the gate's reason" \
  'am(25) | (.eligible | not) and .why == ["not ready: checks are red"]'
am_check "a draft stays out" 'am(26) | (.eligible | not) and .why == ["not ready: draft"]'
am_check "a major split across PRs says what it belongs with" 'why(27; "belongs with #28")'
am_check "a title without the prefix stays out, and so does one that only mentions it" \
  'why(29; "title does not say deps-dev") and why(30; "title does not say deps-dev")'
check "a red default branch keeps every PR waiting" \
  '.repos[] | select(.name == "red") | .dependabot_prs[0].auto_merge
   | (.eligible | not) and .why == ["the default branch is red: Nightly"]' "$am"
check "a red run of Dependabot's own does not" \
  '.repos[] | select(.name == "own-red") | .dependabot_prs[0].auto_merge.eligible' "$am"
# The repository "clean" with workflows of its own, each with the kind of push
# that starts it and its runs, newest first, as [event, status, conclusion, commit]:
# "head" is the head of main, from 2026-10-29T00:00:00Z.
am_head() {
  jq --argjson w "$(jq -cn "$1")" '(.repos[] | select(.name == "clean")) |= (.repo.head_sha as $sha
      | .workflows = [$w | to_entries[] | {id: (.key + 1), name: .value.name, path: ".github/workflows/\(.value.name).yml",
          state: "active", file: "ok", push: .value.push} + (.value.over // {})]
      | .runs = ([$w | to_entries[] | {key: (.key + 1 | tostring), value: [.value.runs | to_entries[]
          | {id: .key, event: .value[0], status: .value[1], conclusion: .value[2], run_attempt: 1,
             created_at: "2026-10-29T0\(9 - .key):00:00Z", head_sha: (if .value[3] == "head" then $sha else "b" * 40 end),
             url: "u", triggered_by: "x"}]}] | from_entries))' "$am_fixture" | KOGUT_NOW="${2:-2026-10-30T12:00:00Z}" jq -f scripts/signals.jq
}
am_unjudged="$(am_head '[
  {name: "ci", push: "every", runs: [["workflow_dispatch", "in_progress", null, "head"], ["push", "completed", "success", "old"]]},
  {name: "images", push: "every", runs: [["push", "completed", "cancelled", "head"], ["push", "completed", "success", "old"]]},
  {name: "lint", push: "every", runs: [["push", "completed", "success", "head"]]},
  {name: "scan", push: "every", runs: [["push", "completed", "success", "old"]]},
  {name: "unread", push: null, over: {file: "unread"}, runs: [["push", "completed", "success", "old"]]}]')"
check "a head CI has not judged keeps every PR waiting: a run still going, a cancelled one, or none" \
  "$am_helpers"' am(1) == {eligible: false, why: ["the default branch'"'"'s head has no CI verdict yet: ci (running), images (cancelled), scan (not started), unread (not started)"]}
     and (repo("clean") | .ci_failing == [] and .ci_head.judged == ["lint"]
       and (.ci_head.unjudged | map(.state)) == ["running", "cancelled", "not started", "not started"])' "$am_unjudged"
check "the gate itself is unchanged, and nothing about the head is a finding" \
  'repo("clean") | (.dependabot_prs[] | select(.number == 1) | .ready_to_merge) and all(.findings[]; .kind | startswith("ci") | not)' "$am_unjudged"
check "a schedule, a push to other paths, a skipped run or a push to a tag asks for no verdict on the head" \
  "$am_helpers"' am(1).eligible and (repo("clean") | .ci_head.unjudged == [] and .ci_head.judged == ["paths-here"])' \
  "$(am_head '[
    {name: "nightly", push: null, runs: [["schedule", "in_progress", null, "head"], ["schedule", "completed", "success", "old"]]},
    {name: "docs", push: "paths", runs: [["push", "completed", "success", "old"]]},
    {name: "comments", push: null, runs: [["issue_comment", "completed", "skipped", "head"]]},
    {name: "release", push: "every", runs: [["workflow_dispatch", "completed", "success", "old"]]},
    {name: "paths-here", push: "paths", runs: [["push", "completed", "success", "head"]]}]')"
check "a push that matched the paths, or a run started by hand, does ask for one" \
  "$am_helpers"' (am(1).eligible | not) and (repo("clean") | .ci_head.unjudged | map(.name)) == ["docs", "release"]' \
  "$(am_head '[
    {name: "docs", push: "paths", runs: [["push", "queued", null, "head"], ["push", "completed", "success", "old"]]},
    {name: "release", push: null, runs: [["workflow_dispatch", "completed", "cancelled", "head"]]}]')"
check "a snapshot from before push was read from the files judges as it did" \
  "$am_helpers"' am(1).eligible and repo("clean").ci_head == null' \
  "$(jq '(.repos[] | select(.name == "clean")) |= (.workflows = [{id: 1, name: "ci", path: ".github/workflows/ci.yml", state: "active"}]
      | .runs = {"1": [{id: 1, event: "push", status: "in_progress", conclusion: null, created_at: "2026-10-29T09:00:00Z", head_sha: .repo.head_sha, url: "u"}]})' "$am_fixture" |
    KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq)"
check "a head that could not be read keeps every PR waiting too" \
  "$am_helpers"' am(1) == {eligible: false, why: ["the default branch'"'"'s head could not be read"]}' \
  "$(jq '(.repos[] | select(.name == "clean")) |= (.repo.head_sha = null | .workflows = [{id: 1, name: "ci", path: ".github/workflows/ci.yml",
      state: "active", push: "every"}])' "$am_fixture" | KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq)"
head_digest='[.[] | select(.name == "clean") | {status, line: (.text | split("\n") | map(select(startswith("**Head not judged:**"))))}]'
check "the digest says so once the head is six hours old, and the colour stays" \
  '.[0][0].line == [] and .[1][0].line == ["**Head not judged:** CI has given no verdict on the head of main since 2026-10-29 00:00 UTC: ci (running)."]
     and .[0][0].status == .[1][0].status and .[2][0].line == []' \
  "$(ci='[{"name": "ci", "push": "every", "runs": [["push", "in_progress", null, "head"], ["push", "completed", "success", "old"]]}]'
    { am_head "$ci" 2026-10-29T05:59:00Z; am_head "$ci" 2026-10-29T06:00:00Z; echo "$am"; } | jq -c -f scripts/digest.jq | jq -c "$head_digest" | jq -s .)"
am_off() { jq "$1" "$am_fixture" | KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq; }
check "enabled: false merges nothing" \
  '.repos[0].dependabot_prs[0].auto_merge | (.eligible | not) and .why == ["auto-merge is off"]' \
  "$(am_off '.policy.auto_merge.enabled = false')"
check "a missing setting merges nothing" \
  '.repos[0].dependabot_prs[0].auto_merge | (.eligible | not) and .why == ["auto-merge is off"]' \
  "$(am_off 'del(.policy.auto_merge)')"
check "a setting of the wrong shape merges nothing" \
  '.repos[0].dependabot_prs[0].auto_merge | (.eligible | not) and .why == ["auto-merge is off"]' \
  "$(am_off '.policy.auto_merge = true')"
check "without a cooldown setting nothing is old enough" \
  '.repos[0].dependabot_prs[0].auto_merge | (.eligible | not) and any(.why[]; contains("waits the full unknown-day cooldown"))' \
  "$(am_off 'del(.policy.cooldown_days)')"
check "the config turns it on, with a limit" \
  '.policy.auto_merge | .enabled == true and (.limit_per_repo | type) == "number" and .limit_per_repo > 0' "$(cat kogut.config.json)"

echo
echo "feature requests"
# Each argument is a jq expression for an issue. Single-quoted, so the shell leaves it alone.
needs_of() {
  jq -cn 'def base: {labeled: [{actor: "example", at: "2026-11-01T00:00:00Z"}], approvals: [], labels: [{name: "kogut-feature"}], comments: []};
          def plan($at): {author: {login: "kogut-agent[bot]"}, createdAt: $at, body: "The plan\n<!-- kogut-plan -->"};
          def said($who; $at): {author: {login: $who}, createdAt: $at, body: "Words"};
          def approved($who; $at): .approvals += [{actor: $who, at: $at}] | .labels += [{name: "kogut-plan-approved"}];
          '"$1" |
    jq --arg owner example --arg app kogut-agent --argjson enabled "${2:-true}" --argjson prs "${3:-[]}" -f scripts/feature-state.jq
}
check "the owner's label asks for a plan first" '. == "plan"' "$(needs_of 'base')"
check "a repository outside policy.feature.repos takes none" '. == "not-enabled"' "$(needs_of 'base' false)"
check "someone else's label makes no feature request" '. == "unauthorized"' \
  "$(needs_of 'base | .labeled = [{actor: "mallory", at: "2026-11-01T00:00:00Z"}]')"
check "the latest label decides" '. == "unauthorized"' \
  "$(needs_of 'base | .labeled += [{actor: "mallory", at: "2026-11-02T00:00:00Z"}]')"
check "a kogut PR that names it carries it on" '. == "in-progress"' "$(needs_of 'base' true '[5]')"
check "a plan waits for the owner" '. == "owner"' "$(needs_of 'base | .comments = [plan("2026-11-02T00:00:00Z")]')"
check "the owner answering a plan asks for a new one" '. == "plan"' \
  "$(needs_of 'base | .comments = [plan("2026-11-02T00:00:00Z"), said("example"; "2026-11-03T00:00:00Z")]')"
check "the owner speaking before the plan changes nothing" '. == "owner"' \
  "$(needs_of 'base | .comments = [said("example"; "2026-11-01T12:00:00Z"), plan("2026-11-02T00:00:00Z")]')"
check "someone else answering a plan changes nothing" '. == "owner"' \
  "$(needs_of 'base | .comments = [plan("2026-11-02T00:00:00Z"), said("mallory"; "2026-11-03T00:00:00Z")]')"
check "the owner's approval after the plan lets kogut build" '. == "build"' \
  "$(needs_of 'base | .comments = [plan("2026-11-02T00:00:00Z")] | approved("example"; "2026-11-03T00:00:00Z")')"
check "an approval stands when the owner comments after it" '. == "build"' \
  "$(needs_of 'base | .comments = [plan("2026-11-02T00:00:00Z"), said("example"; "2026-11-04T00:00:00Z")] | approved("example"; "2026-11-03T00:00:00Z")')"
check "a new plan needs a new approval" '. == "owner"' \
  "$(needs_of 'base | .comments = [plan("2026-11-02T00:00:00Z"), plan("2026-11-04T00:00:00Z")] | approved("example"; "2026-11-03T00:00:00Z")')"
check "someone else's approval does not count" '. == "owner"' \
  "$(needs_of 'base | .comments = [plan("2026-11-02T00:00:00Z")] | approved("mallory"; "2026-11-03T00:00:00Z")')"
check "an approval label taken off again does not count" '. == "owner"' \
  "$(needs_of 'base | .comments = [plan("2026-11-02T00:00:00Z")] | approved("example"; "2026-11-03T00:00:00Z") | .labels = [{name: "kogut-feature"}]')"
check "an approval with no plan approves nothing" '. == "plan"' \
  "$(needs_of 'base | approved("example"; "2026-11-03T00:00:00Z")')"
check "a plan copied by someone else is no plan" '. == "plan"' \
  "$(needs_of 'base | .comments = [said("mallory"; "2026-11-02T00:00:00Z") + {body: "<!-- kogut-plan -->"}]')"
check "a comment from kogut without the marker is no plan" '. == "plan"' \
  "$(needs_of 'base | .comments = [said("kogut-agent[bot]"; "2026-11-02T00:00:00Z")]')"
check "an idea kogut opened becomes a request once the owner labels it" '. == "plan"' \
  "$(needs_of 'base + {author: {login: "kogut-agent[bot]"}} | .labels += [{name: "kogut-idea"}]')"
check "kogut labelling its own idea makes no request" '. == "unauthorized"' \
  "$(needs_of 'base + {author: {login: "kogut-agent[bot]"}} | .labeled = [{actor: "kogut-agent[bot]", at: "2026-11-01T00:00:00Z"}] | .labels += [{name: "kogut-idea"}]')"
check "the kogut-idea label approves nothing" '. == "owner"' \
  "$(needs_of 'base | .comments = [plan("2026-11-02T00:00:00Z")] | .labels += [{name: "kogut-idea"}]')"

features_in="$(jq '.policy.feature = {repos: ["alpha"], followup_limit: 8}
  | (.repos[] | select(.name == "alpha")).features = [
      {number: 90, title: "A feature", url: "https://example/90", labels: [], comments: [], approvals: [], labeled: [{actor: "example", at: "2026-10-01T00:00:00Z"}]}]
  | (.repos[] | select(.name == "beta")).features = [
      {number: 91, title: "Elsewhere", url: "https://example/91", labels: [], comments: [], approvals: [], labeled: [{actor: "example", at: "2026-10-01T00:00:00Z"}]}]
  | (.repos[] | select(.name == "alpha") | .prs[] | select(.number == 31)).body += "\n<!-- kogut-feature: 90 -->"' tests/fixtures/state.json |
  KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq)"
check "the digest lists a feature request with what it needs" \
  'repo("alpha") | .features == [{number: 90, title: "A feature", url: "https://example/90", prs: [], needs: "plan"}]' "$features_in"
check "only a repository in policy.feature.repos takes one" 'repo("beta") | .features[0].needs == "not-enabled"' "$features_in"
check "no setting means no repository takes one" \
  'repo("alpha") | .features == [] and all(.kogut_prs[]; .feature == false)' "$signals"
check "the daily digest says what a feature request waits for" \
  '(.[0].text | contains("**Feature plans waiting for you:** [#1]")) and .[0].status == "yellow"
   and (.[1].text | contains("**Features waiting for kogut:** [#1]")) and .[1].status == "yellow"' \
  "$(digest_of '(quiet + {features: [one + {needs: "owner"}]}), (quiet + {features: [one + {needs: "build"}]})')"

title_of() { printf '%s\n\n%s\n' "$1" "Body" >"$title_dir/text"; bash -c 'source scripts/lib.sh; kogut_fix_title "$1" "${2:-}"' _ "$title_dir/text" "${2:-}" 2>&1 | jq -Rs .; }
title_dir="$(mktemp -d)"
check "a feat title is refused on the maintenance path" 'contains("must be a maintenance Conventional Commit")' "$(title_of 'feat: a thing')"
check "a feat title passes only on the feature path" '. == "feat: a thing\n"' "$(title_of 'feat: a thing' feature)"
check "a maintenance title passes on either path" '. == "fix: a thing\n\n" or . == "fix: a thing\n"' "$(title_of 'fix: a thing' feature)"
check "the feature path still wants a Conventional Commit" 'contains("must be a feature Conventional Commit")' "$(title_of 'a thing' feature)"
body_of() { printf 'docs: a thing\n\n%s\n' "$1" >"$title_dir/text"; bash -c 'source scripts/lib.sh; kogut_fix_title "$1"' _ "$title_dir/text" 2>&1 | jq -Rs .; }
check "a closing keyword before a reference is refused, in any form GitHub reads" \
  'length == 9 and all(.[]; contains("uses a closing keyword"))' \
  "$(jq -cs . <<<"$(body_of '**After the merge.** Close #588, #589 and #590.') $(body_of 'This fixes #12.')
    $(body_of 'Resolved: #3') $(body_of 'Closes AKogut/flakemetry#591') $(body_of 'FIXED [#7](https://github.com/AKogut/x/pull/7)')
    $(body_of 'closed https://github.com/AKogut/x/issues/9') $(body_of 'It resolves #1 and more.') $(body_of '(fix #2)')
    $(body_of 'Line one.
Fixes #4')")"
check "a reference without a keyword, or the words without a reference, passes" \
  'length == 6 and all(.[]; . == "docs: a thing\n")' \
  "$(jq -cs . <<<"$(body_of 'Refs #591') $(body_of 'Dependabot shut #590 itself, and #206 fixed the retry.')
    $(body_of 'The fix in #206 closes the gap.') $(body_of 'A prefix #1 and an affix #2.') $(body_of 'Fixes the retry; see #206.')
    $(body_of 'Closed pull requests: #588 and #589.')")"
check "the title is checked too, since a squash commit carries it" 'contains("uses a closing keyword")' \
  "$(title_of 'fix: closes #12')"
rm -rf "$title_dir"

check "a feature cannot ask to change workflows" 'contains("cannot change .github/workflows/")' \
  "$(KOGUT_HOLD_FILE=/nonexistent ./scripts/open-fix-pr.sh flakemetry some-fix --feature 1 --workflows 2>&1 | jq -Rs .)"
check "a PR is a task or a feature, not both" 'contains("usage:")' \
  "$(KOGUT_HOLD_FILE=/nonexistent ./scripts/open-fix-pr.sh flakemetry some-fix --task 1 --feature 2 2>&1 | jq -Rs .)"

size_dir="$(mktemp -d)"
git -C "$size_dir" init -q
git -C "$size_dir" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m base
size_of() { bash -c 'source scripts/lib.sh; kogut_feature_size "$1" "${2:-}" && echo fits' _ "$size_dir" "${1:-}" 2>&1 | jq -Rs .; }
seq 1 1400 >"$size_dir/small.txt"
git -C "$size_dir" add -A
check "a feature within the limit fits" '. == "fits\n"' "$(size_of)"
check "what the PR already holds counts" 'contains("the limit is 1500")' \
  "$(size_of '{"files": [{"path": "other.txt", "additions": 200, "deletions": 0}]}')"
check "a file changed twice counts once" '. == "fits\n"' \
  "$(size_of '{"files": [{"path": "small.txt", "additions": 50, "deletions": 0}]}')"
seq 1 5000 >"$size_dir/package-lock.json"
mkdir -p "$size_dir/app"
seq 1 5000 >"$size_dir/app/pnpm-lock.yaml"
git -C "$size_dir" add -A
check "a lockfile does not count" '. == "fits\n"' "$(size_of)"
# A name outside ASCII, which git quotes unless it is asked not to.
accented=$'caf\303\251'
mkdir "$size_dir/$accented"
seq 1 5000 >"$size_dir/$accented/package-lock.json"
git -C "$size_dir" add -A
check "nor does one in a directory git would quote" '. == "fits\n"' "$(size_of)"
seq 1 1600 >"$size_dir/small.txt"
git -C "$size_dir" add -A
check "too many lines are refused" 'contains("changes 1600 lines") and contains("split it")' "$(size_of)"
seq 1 10 >"$size_dir/small.txt"
for i in $(seq 1 31); do echo x >"$size_dir/f$i.txt"; done
git -C "$size_dir" add -A
check "too many files are refused" 'contains("changes 32 files")' "$(size_of)"
rm -rf "$size_dir"

# What lib.sh asks GitHub about an issue, with the reads that match RD_FAIL
# failing as gh fails: GitHub's error on stdout, after a first page of comments.
# The helpers are called as the scripts call them, inside $(...). RD_EVENTS are
# the pages of the issue's events, of which gh gives the first alone unless it
# is asked for every one.
rd_dir="$(mktemp -d)"
mkdir "$rd_dir/bin"
cat >"$rd_dir/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"/comments?"*) echo '{"author": {"login": "kogut-agent[bot]"}, "createdAt": "2026-11-01T10:00:00Z", "body": "the first plan"}' ;;
esac
# shellcheck disable=SC2254 # RD_FAIL is a pattern
case "$*" in
  $RD_FAIL) echo '{"message": "Server Error", "status": "502"}'; echo "gh: Server Error (HTTP 502)" >&2; exit 1 ;;
esac
case "$*" in
  "api repos/"*"/issues/4") echo '{"state": "open", "labels": [{"name": "kogut-task"}, {"name": "kogut-feature"}], "user": {"login": "x"}, "body": ""}' ;;
  *"/events?"*)
    filter=. prev="" pages=1
    for arg in "$@"; do
      [ "$prev" != --jq ] || filter="$arg"
      [ "$arg" != --paginate ] || pages=100
      prev="$arg"
    done
    jq -rc ".[:$pages][] | $filter" <<<"${RD_EVENTS:-[]}" ;;
  "pr list "*) echo '[]' ;;
esac
EOF
chmod +x "$rd_dir/bin/gh"
jq '.repos = [{name: "flakemetry", path: "/nonexistent"}]' kogut.config.json >"$rd_dir/config.json"
read_of() { # the pattern of the read that fails, then the helper and its arguments
  RD_FAIL="$1" RD_CONFIG="$rd_dir/config.json" PATH="$rd_dir/bin:$PATH" bash -c 'set -euo pipefail
    source scripts/lib.sh; KOGUT_CONFIG="$RD_CONFIG"; got="$("$@")"; echo "went on: $got"' _ "${@:2}" 2>&1 | jq -Rs .
}
check "an issue GitHub did not give is not taken for a closed one" \
  'contains("#4 could not be read: try again") and (contains("is not open") or contains("went on") | not)' \
  "$(read_of '*/issues/4' kogut_task_check o/flakemetry 4)"
check "nor are its events taken for a label somebody else added" \
  'contains("who labelled #4 could not be read: try again") and (contains("not by the owner") or contains("went on") | not)' \
  "$(read_of '*/events?*' kogut_task_check o/flakemetry 4)"
rd_pages() { # who added the label on the first page of events, then who did on the second
  jq -cn --arg first "$1" --arg second "$2" 'def labelled($who; $at): if $who == "" then empty
      else {event: "labeled", label: {name: "kogut-task"}, actor: {login: $who}, created_at: $at} end;
    [[labelled($first; "2026-11-01T10:00:00Z"), {event: "subscribed", actor: {login: "x"}, created_at: "2026-11-01T11:00:00Z"}],
     [labelled($second; "2026-11-02T10:00:00Z")]]'
}
rd_owner="$(jq -r '.owner' kogut.config.json)"
check "the owner's label counts when it is past the first page of events" \
  '. == "went on: task\n"' "$(RD_EVENTS="$(rd_pages "" "$rd_owner")" read_of '' kogut_task_check o/flakemetry 4)"
check "and an older label of the owner's does not cover a later one somebody else added" \
  'contains("#4 was labelled kogut-task by stranger, not by the owner") and (contains("went on") | not)' \
  "$(RD_EVENTS="$(rd_pages "$rd_owner" stranger)" read_of '' kogut_task_check o/flakemetry 4)"
check "a feature request GitHub did not give is not taken for a closed one" \
  'contains("#4 could not be read: try again") and (contains("is not open") or contains("went on") | not)' \
  "$(read_of '*/issues/4' kogut_feature_state o/flakemetry flakemetry 4)"
check "and its state is not told from part of its comments" \
  'contains("the comments on #4 could not be read: try again") and (contains("went on") | not)' \
  "$(read_of '*/comments?*' kogut_feature_state o/flakemetry flakemetry 4)"
check "nor without its events" \
  'contains("who labelled #4 could not be read: try again") and (contains("went on") | not)' \
  "$(read_of '*/events?*' kogut_feature_state o/flakemetry flakemetry 4)"
check "nor without the PRs that may build it already" \
  'contains("open PRs could not be read: try again") and (contains("went on") | not)' \
  "$(read_of 'pr list *' kogut_feature_state o/flakemetry flakemetry 4)"
check "a default branch nobody could tell stops the script, and is not an empty name" \
  'contains("the default branch of flakemetry could not be read") and (contains("went on") | not)' \
  "$(read_of 'repo view *' kogut_default_branch flakemetry)"
rm -rf "$rd_dir"

echo
echo "agents: the plan"
plan_of() {
  jq -cn 'def repo($n; $tasks; $features): {name: $n, tasks: $tasks, features: $features};
          def r($n; $o): {name: $n} + $o;
          def t($n): {number: $n, url: "u\($n)", needs: "start", auto: false};
          def f($n; $needs): {number: $n, url: "u\($n)", needs: $needs};
          def red($n; $run): {name: $n, path: ".github/workflows/\($n).yml", latest_run: {id: $run, url: "r\($run)"}, cause: {kind: "infra"}};
          def pr($n): {number: $n, url: "p\($n)", semver: "patch", ready_to_merge: true, bump: null, belongs_with: []};
          def major($n): pr($n) + {semver: "major"};
          def mine($n; $needs): {number: $n, url: "k\($n)", needs: $needs};
          {mode: "tasks", shared_updates: []} + ('"$1"')' | jq -c -f scripts/agent-plan.jq
}
check "one writer per repository, oldest first" \
  '([.run[] | [.repo, .number]] == [["a", 1]]) and ([.waiting[] | [.number, .why]] == [[2, "one writer per repository"]])' \
  "$(plan_of '{repos: [repo("a"; [t(2), t(1)]; [])], holds: {}, busy: {}, limit: 3}')"
check "several repositories run at once" '[.run[].repo] == ["a", "b"] and .waiting == []' \
  "$(plan_of '{repos: [repo("a"; [t(1)]; []), repo("b"; [t(2)]; [])], holds: {}, busy: {}, limit: 3}')"
check "the limit holds the rest back, and says so" \
  '[.run[].repo] == ["a", "b"] and ([.waiting[] | [.repo, .why]] == [["c", "over the limit of 2 per run"]])' \
  "$(plan_of '{repos: [repo("a"; [t(1)]; []), repo("b"; [t(2)]; []), repo("c"; [t(3)]; [])], holds: {}, busy: {}, limit: 2}')"
check "the owner's work goes before kogut's own, across repositories" '[.run[].number] == [5]' \
  "$(plan_of '{repos: [repo("a"; [t(1) + {auto: true}]; []), repo("b"; [t(5)]; [])], holds: {}, busy: {}, limit: 1}')"
check "a repository on hold waits" \
  '.run == [] and ([.waiting[] | [.number, .why]] == [[1, "on hold"], [2, "on hold"]])' \
  "$(plan_of '{repos: [repo("a"; [t(1), t(2)]; [])], holds: {a: "on hold since x"}, busy: {}, limit: 3}')"
check "a repository with a fix in progress waits" \
  '.run == [] and (.waiting[0].why == "a fix is in progress: my-fix")' \
  "$(plan_of '{repos: [repo("a"; [t(1)]; [])], holds: {}, busy: {a: ["my-fix"]}, limit: 3}')"
check "a feature that needs a plan or may build counts, one waiting for the owner does not" \
  '([.run[] | [.repo, .lane, .needs]] == [["a", "feature", "plan"], ["b", "feature", "build"]]) and .waiting == []' \
  "$(plan_of '{repos: [repo("a"; []; [f(1; "plan")]), repo("b"; []; [f(2; "build")]), repo("c"; []; [f(3; "owner"), f(4; "in-progress"), f(5; "unauthorized"), f(6; "not-enabled")])], holds: {}, busy: {}, limit: 3}')"
check "a task that needs nothing, or a repository that could not be read, gives no work" '.run == [] and .waiting == []' \
  "$(plan_of '{repos: [repo("a"; [t(1) + {needs: "owner"}, t(2) + {needs: "in-progress"}, t(3) + {needs: "unauthorized"}]; []), {name: "b", error: "boom"}], holds: {}, busy: {}, limit: 3}')"
check "each entry says whether it writes: a task and a build do, a plan does not" \
  '[.run[] | [.role, .lane, .needs, .writes]] == [["fixer", "task", "start", true], ["fixer", "feature", "plan", false], ["fixer", "feature", "build", true]]' \
  "$(plan_of '{repos: [repo("a"; [t(1)]; []), repo("b"; []; [f(2; "plan")]), repo("c"; []; [f(3; "build")])], holds: {}, busy: {}, limit: 3}')"
check "a plan runs beside a writer in the same repository, and a second writer waits" \
  '([.run[].number] == [1, 2]) and ([.waiting[] | [.number, .why]] == [[3, "one writer per repository"]])' \
  "$(plan_of '{repos: [repo("a"; [t(1)]; [f(2; "plan"), f(3; "build")])], holds: {}, busy: {}, limit: 3}')"
check "a fix in progress holds back the writers, not a plan" \
  '([.run[].number] == [2]) and ([.waiting[] | [.number, .why]] == [[1, "a fix is in progress: my-fix"]])' \
  "$(plan_of '{repos: [repo("a"; [t(1)]; [f(2; "plan")])], holds: {}, busy: {a: ["my-fix"]}, limit: 3}')"
check "a plan waits while its repository is on hold" \
  '.run == [] and ([.waiting[] | [.number, .why]] == [[2, "on hold"]])' \
  "$(plan_of '{repos: [repo("a"; []; [f(2; "plan")])], holds: {a: "on hold since x"}, busy: {}, limit: 3}')"
check "plans count towards the limit" \
  '([.run[].number] == [1, 2]) and ([.waiting[] | [.number, .why]] == [[3, "over the limit of 2 per run"]])' \
  "$(plan_of '{repos: [repo("a"; []; [f(1; "plan"), f(2; "plan"), f(3; "plan")])], holds: {}, busy: {}, limit: 2}')"
check "a red workflow gets a ci-doctor, with its latest run and the cause code read" \
  '[.run[] | [.role, .repo, .path, .run, .url, .cause, .writes]] == [["ci-doctor", "a", ".github/workflows/ci.yml", 11, "r11", "infra", false]]' \
  "$(plan_of '{mode: "sweep", repos: [r("a"; {ci_failing: [red("ci"; 11)]})], holds: {}, busy: {}, limit: 3}')"
check "a red workflow with no file in .github/workflows waits for the main session, and one with a file still gets a ci-doctor" \
  '([.run[] | [.role, .path, .run]] == [["ci-doctor", ".github/workflows/ci.yml", 11]]) and ([.waiting[] | [.role, .path, .run, .why]] == [["ci-doctor", "dynamic/dependabot/dependabot-updates", 12, "no workflow file in .github/workflows: the main session reads it itself with ./scripts/failed-log.sh"]])' \
  "$(plan_of '{mode: "analyze", repos: [r("a"; {ci_failing: [red("ci"; 11), red("dependabot-updates"; 12) + {path: "dynamic/dependabot/dependabot-updates"}]})], holds: {}, busy: {}, limit: 3}')"
check "a red workflow whose latest run GitHub refused to start waits for the main session, since it left no log" \
  '.run == [] and ([.waiting[] | [.role, .path, (.why | startswith("GitHub refused to start its latest run"))]] == [["ci-doctor", ".github/workflows/ci.yml", true]])' \
  "$(plan_of '{mode: "analyze", repos: [r("a"; {ci_failing: [red("ci"; 11) + {latest_run: {id: 11, url: "r11", conclusion: "startup_failure"}}]})], holds: {}, busy: {}, limit: 3}')"
check "a ready major gets an upgrade review, and neither a major in its cooldown nor a minor does" \
  '[.run[] | [.role, .key, [.prs[].number]]] == [["upgrade-reviewer", "a#1", [1]]]' \
  "$(plan_of '{mode: "sweep", repos: [r("a"; {dependabot_prs: [major(1), major(2) + {ready_to_merge: false}, pr(3) + {semver: "minor"}]})], holds: {}, busy: {}, limit: 3}')"
check "majors split across PRs are reviewed together, though the gate holds each" \
  '[.run[] | [.key, [.prs[].number]]] == [["a#4", [4, 5]]]' \
  "$(plan_of '{mode: "sweep", repos: [r("a"; {dependabot_prs: [major(4) + {ready_to_merge: false, belongs_with: [5]}, major(5) + {ready_to_merge: false, belongs_with: [4]}]})], holds: {}, busy: {}, limit: 3}')"
shared='{package: "x", to: "2.0.0", prs: [{repo: "a", number: 1, url: "p1"}, {repo: "b", number: 7, url: "p7"}]}'
both='[r("a"; {dependabot_prs: [major(1) + {bump: {package: "x", to: "2.0.0"}}]}), r("b"; {})]'
check "an update in several repositories is reviewed once, and a PR that only carries it gets no review of its own" \
  '[.run[] | [.key, .package, .to, [.prs[] | "\(.repo)#\(.number)"]]] == [["x@2.0.0", "x", "2.0.0", ["a#1", "b#7"]]]' \
  "$(plan_of '{mode: "sweep", shared_updates: ['"$shared"'], repos: '"$both"', holds: {}, busy: {}, limit: 3}')"
check "a shared update leaves out a repository on hold" '[.run[] | [.prs[] | "\(.repo)#\(.number)"]] == [["a#1"]]' \
  "$(plan_of '{mode: "sweep", shared_updates: ['"$shared"'], repos: '"$both"', holds: {b: "x"}, busy: {}, limit: 3}')"
check "and waits when all of them are" '.run == [] and ([.waiting[] | [.key, .why]] == [["x@2.0.0", "on hold"]])' \
  "$(plan_of '{mode: "sweep", shared_updates: ['"$shared"'], repos: '"$both"', holds: {a: "x", b: "x"}, busy: {}, limit: 3}')"
check "a kogut PR that needs fixing, an answer or a refresh gets a fixer, one waiting for the owner or CI does not" \
  '[.run[] | [.role, .lane, .repo, .number, .url, .needs, .writes]] == [["fixer", "follow-up", "a", 30, "k30", "fix-ci", true], ["fixer", "follow-up", "b", 31, "k31", "answer", true], ["fixer", "follow-up", "c", 32, "k32", "refresh", true]] and .waiting == []' \
  "$(plan_of '{mode: "sweep", repos: [r("a"; {kogut_prs: [mine(30; "fix-ci")]}), r("b"; {kogut_prs: [mine(31; "answer")]}), r("c"; {kogut_prs: [mine(32; "refresh")]}), r("d"; {kogut_prs: [mine(33; "owner"), mine(34; "review"), mine(35; "cooldown"), mine(36; "wait")]})], holds: {}, busy: {}, limit: 3}')"
check "a kogut PR whose commits, reviews and comments could not be read gets no fixer, and waits for nothing" \
  '.run == [] and .waiting == []' \
  "$(plan_of '{mode: "sweep", repos: [r("a"; {kogut_prs: [mine(37; "unread")]})], holds: {}, busy: {}, limit: 3}')"
check "a follow-up goes before a task in the same repository" \
  '([.run[] | [.lane, .number]] == [["follow-up", 30]]) and ([.waiting[] | [.number, .why]] == [[1, "one writer per repository"]])' \
  "$(plan_of '{mode: "sweep", repos: [r("a"; {kogut_prs: [mine(30; "fix-ci")], tasks: [t(1)]})], holds: {}, busy: {}, limit: 3}')"
check "readers run first, and only fixers count towards the limit" \
  '([.run[].role] == ["ci-doctor", "upgrade-reviewer", "fixer"]) and ([.waiting[] | [.repo, .number, .why]] == [["d", 2, "over the limit of 1 per run"]])' \
  "$(plan_of '{mode: "sweep", repos: [r("a"; {ci_failing: [red("ci"; 11)]}), r("b"; {dependabot_prs: [major(1)]}), r("c"; {tasks: [t(1)]}), r("d"; {tasks: [t(2)]})], holds: {}, busy: {}, limit: 1}')"
check "a reader in a repository on hold waits" \
  '.run == [] and ([.waiting[] | [.role, .why]] == [["ci-doctor", "on hold"], ["upgrade-reviewer", "on hold"]])' \
  "$(plan_of '{mode: "sweep", repos: [r("a"; {ci_failing: [red("ci"; 11)], dependabot_prs: [major(1)]})], holds: {a: "x"}, busy: {}, limit: 3}')"
every='[r("a"; {ci_failing: [red("ci"; 11)]}), r("b"; {dependabot_prs: [major(1)]}), r("c"; {kogut_prs: [mine(30; "fix-ci")]}), r("d"; {tasks: [t(1)], features: [f(2; "plan")]})]'
check "analyze starts only the readers" '([.run[].role] == ["ci-doctor", "upgrade-reviewer"]) and .waiting == []' \
  "$(plan_of '{mode: "analyze", repos: '"$every"', holds: {}, busy: {}, limit: 3}')"
check "tasks starts only tasks and features" '([.run[] | [.role, .lane]] == [["fixer", "task"], ["fixer", "feature"]]) and .waiting == []' \
  "$(plan_of '{mode: "tasks", repos: '"$every"', holds: {}, busy: {}, limit: 3}')"
check "a sweep starts every role, and says how many may run at once" \
  '([.run[] | [.role, .lane]] == [["ci-doctor", null], ["upgrade-reviewer", null], ["fixer", "follow-up"], ["fixer", "task"], ["fixer", "feature"]]) and .limit == 3' \
  "$(plan_of '{mode: "sweep", repos: '"$every"', holds: {}, busy: {}, limit: 3}')"

echo
echo "agents: verdicts kept between runs"
# x 2.0.0 in a#1 from 1.0.0 and in b#7 from 1.5.0, and a review of it recorded
# a day before the clock.
shared_from='{package: "x", to: "2.0.0", prs: [{repo: "a", number: 1, url: "p1", from: "1.0.0"}, {repo: "b", number: 7, url: "p7", from: "1.5.0"}]}'
kept='def v($r; $n; $f; $verdict): {repo: $r, number: $n, fingerprint: ({repo: $r, number: $n} + $f), verdict: $verdict, affected: [], reason: "checked"};
      def kept($at; $prs): {key: "x@2.0.0", judged_at: $at, breaking: ["y is gone"], prs: $prs};
      def both: [v("a"; 1; {from: "1.0.0"}; "merge"), v("b"; 7; {from: "1.5.0"}; "owner")];
      def day: "2026-10-29T12:00:00Z";'
kept_plan() {
  KOGUT_NOW=2026-10-30T12:00:00Z plan_of "$kept"' {mode: "sweep", shared_updates: ['"$shared_from"'], repos: '"$both"',
    holds: {}, busy: {}, limit: 3, verdict_days: 7, verdicts: []} + ('"$1"')'
}
check "each PR of a review carries its fingerprint: where a shared update starts from in it" \
  '(.run[0].prs | map(.fingerprint)) == [{repo: "a", number: 1, from: "1.0.0"}, {repo: "b", number: 7, from: "1.5.0"}] and .reused == []' \
  "$(kept_plan '{}')"
check "a review recorded for the same update in the same PRs is reused, and starts no reviewer" \
  '.run == [] and .waiting == [] and .reused == [{key: "x@2.0.0", package: "x", to: "2.0.0", judged_at: "2026-10-29T12:00:00Z",
     breaking: ["y is gone"], verdicts: [{repo: "a", number: 1, url: "p1", verdict: "merge", affected: [], reason: "checked"},
       {repo: "b", number: 7, url: "p7", verdict: "owner", affected: [], reason: "checked"}]}]' \
  "$(kept_plan '{verdicts: [kept(day; both)]}')"
check "a PR that now takes the package from another version sends the whole review to a reviewer again" \
  '([.run[] | [.key, [.prs[].number]]] == [["x@2.0.0", [1, 7]]]) and .reused == []' \
  "$(kept_plan '{verdicts: [kept(day; [both[0], v("b"; 7; {from: "1.4.0"}; "owner")])]}')"
check "so does a PR that joined the update since" \
  '([.run[] | [.key, [.prs[].number]]] == [["x@2.0.0", [1, 7, 3]]]) and .reused == []' \
  "$(kept_plan '{verdicts: [kept(day; both)], shared_updates: ['"$shared_from"' | .prs += [{repo: "c", number: 3, url: "p3", from: "1.0.0"}]]}')"
check "a verdict older than policy.verdict_days is not reused" '([.run[].key] == ["x@2.0.0"]) and .reused == []' \
  "$(kept_plan '{verdicts: [kept("2026-10-23T11:59:59Z"; both)]}')"
check "without policy.verdict_days nothing is reused" '([.run[].key] == ["x@2.0.0"]) and .reused == []' \
  "$(kept_plan '{verdicts: [kept(day; both)], verdict_days: null}')"
check "another key, a date to come or unreadable, a verdict kogut does not know, or no record at all counts for nothing" \
  '([.run[].key] == ["x@2.0.0"]) and .reused == []' \
  "$(kept_plan '{verdicts: ["text", null, {key: "x@2.0.0"}, kept(day; both) + {key: "x@2.0.1"}, kept("2026-10-31T12:00:00Z"; both),
     kept("yesterday"; both), kept(day; [both[0], both[1] + {verdict: "maybe"}]), kept(day; both) + {breaking: "none"}]}')"
check "of two records, the latest that covers every PR is reused" \
  '.reused[0].judged_at == "2026-10-29T12:00:00Z" and .reused[0].verdicts[1].reason == "newer"' \
  "$(kept_plan '{verdicts: [kept("2026-10-28T12:00:00Z"; both), kept(day; [both[0], both[1] + {reason: "newer"}]), kept("2026-10-29T13:00:00Z"; [both[0]])]}')"
check "a review in a repository on hold waits, and is not reused" \
  '.run == [] and .reused == [] and ([.waiting[] | [.key, .why]] == [["x@2.0.0", "on hold"]])' \
  "$(kept_plan '{verdicts: [kept(day; both)], holds: {a: "x", b: "x"}}')"
major_kept='{key: "a#5", judged_at: day, breaking: [], prs: [v("a"; 5; {updates: [{package: "y", from: "1.0.0", to: "2.0.0"},
  {package: "z", from: "1.0.0", to: "1.1.0"}]}; "merge")]}'
major_of() {
  KOGUT_NOW=2026-10-30T12:00:00Z plan_of "$kept"' {mode: "analyze", repos: [r("a"; {dependabot_prs: [major(5) + {head: "rebased",
    updates: [{package: "z", from: "1.0.0", to: "1.1.0", semver: "minor"}, {package: "y", from: "1.0.0", to: "'"$1"'", semver: "major"}]}]})],
    holds: {}, busy: {}, limit: 3, verdict_days: 7, verdicts: ['"$major_kept"']}'
}
check "a major is reused while its PR carries the same updates, whatever its head" \
  '.run == [] and ([.reused[] | [.key, .package, [.verdicts[].number]]] == [["a#5", null, [5]]])' "$(major_of 2.0.0)"
check "and is reviewed again once Dependabot takes the PR to a newer release" \
  '([.run[] | [.key, .prs[0].fingerprint.updates]] == [["a#5", [{package: "y", from: "1.0.0", to: "2.1.0"}, {package: "z", from: "1.0.0", to: "1.1.0"}]]]) and .reused == []' \
  "$(major_of 2.1.0)"
check "a store file name holds no slash and never starts with a dot" \
  '. == ["%2E.%2F..%2Fevil%401.0.0", "%2Egithub%2312", "%40scope%2Fpkg%402.0.0", "ai-flaky-test-triage%23302"]' \
  "$(jq -cn -L scripts 'include "verdicts"; ["../../evil@1.0.0", ".github#12", "@scope/pkg@2.0.0", "ai-flaky-test-triage#302"] | map(file_name)')"

plan_dir="$(mktemp -d)"
cp -R scripts kogut.config.json "$plan_dir/"
mkdir -p "$plan_dir/.kogut"
cp tests/fixtures/state.json "$plan_dir/.kogut/state.json"
agent_plan() { KOGUT_NOW="$1" KOGUT_HOLD_FILE="$plan_dir/hold.json" "$plan_dir/scripts/agent-plan.sh" "${@:2}" 2>&1 | jq -Rs .; }
check "a sweep plans from the snapshot it just collected, with every role" \
  'fromjson | ([.run[].role] | unique) == ["ci-doctor", "fixer", "upgrade-reviewer"]' "$(agent_plan 2026-10-30T12:30:00Z sweep --state)"
check "a snapshot more than an hour old is refused" 'contains("more than an hour old")' "$(agent_plan 2026-10-30T13:30:00Z sweep --state)"
check "--state names no repository" 'contains("name none")' "$(agent_plan 2026-10-30T12:30:00Z sweep --state alpha)"
check "an unknown mode is refused" 'contains("usage: agent-plan.sh")' "$(agent_plan 2026-10-30T12:30:00Z everything --state)"
rm -rf "$plan_dir"
check "the config sets a limit" '.policy.parallel_agents > 0 and (.policy.feature.repos | length) > 0' "$(cat kogut.config.json)"
check "the config keeps upgrade verdicts for a week" '.policy.verdict_days == 7' "$(cat kogut.config.json)"

# verdicts.sh records what the reviewers of the fixture's plan returned, with
# vite renamed to a package whose name would climb out of the store as a path.
kept_dir="$(mktemp -d)"
kept_root="$kept_dir/root"
kept_store="$kept_root/.kogut/verdicts"
mkdir -p "$kept_root/.kogut"
cp -R scripts "$kept_root/"
jq '.owner = "example" | .repos = [("alpha", "beta", "delta", "epsilon", "gamma") | {name: ., path: "../\(.)"}]' kogut.config.json \
  >"$kept_root/kogut.config.json"
jq '(.repos[].prs[]? | select(.title | test("bump vite from")) | .title) |= sub("vite"; "../../evil")' tests/fixtures/state.json \
  >"$kept_root/.kogut/state.json"
kept_plan_at() { KOGUT_NOW="$1" KOGUT_HOLD_FILE="$kept_dir/hold.json" "$kept_root/scripts/agent-plan.sh" sweep --state 2>&1; }
record_at() { KOGUT_NOW="$1" "$kept_root/scripts/verdicts.sh" record "$2" 2>&1 | jq -Rs .; }
kept_files() { (cd "$kept_store" 2>/dev/null && ls -A) | jq -Rsc 'split("\n") | map(select(. != ""))'; }
kept_plan_at 2026-10-30T12:10:00Z >"$kept_dir/plan.json"
# The workflow's output for that plan: the shape the Workflow tool writes.
jq 'def merge($e): [$e.prs[] | {repo, number, verdict: "merge", affected: [], reason: "nothing it uses changed"}];
    [.run[] | . as $e | . + {review: null}
      | if .role != "upgrade-reviewer" then . + {result: {}}
        elif .key == "delta#26" then (. + {result: {breaking: [], verdicts: []}}), (. + {result: null})
        elif .key == "next@16.4.3" then . + {result: {breaking: [], verdicts: [merge($e)[0],
          {repo: "gamma", number: 5, verdict: "merge", affected: [], reason: "a PR the review was not given"}]}}
        elif .key == "@opentelemetry/core@3.0.0" then . + {result: {breaking: ["Resource is gone"],
          verdicts: (merge($e) | .[0].repo = "example/alpha" | .[1] += {verdict: "owner", affected: ["src/otel.ts: Resource"]})}}
        else . + {result: {breaking: [], verdicts: merge($e)}} end]
    | {summary: "kogut-agents", agentCount: length, logs: [], result: {refused: null, results: ., skipped: []}}' \
  "$kept_dir/plan.json" >"$kept_dir/output.json"
check "the fixture's plan has the reviews these checks need" \
  '[.run[] | select(.role == "upgrade-reviewer") | .key] == ["../../evil@8.3.5", "@opentelemetry/core@3.0.0", "delta#12", "delta#14", "delta#26", "next@16.4.3"]' \
  "$(cat "$kept_dir/plan.json")"
check "record refuses a snapshot more than an hour old, and writes nothing" \
  'contains("more than an hour old") and (contains("recorded") | not)' "$(record_at 2026-10-30T13:30:00Z "$kept_dir/output.json")"
jq '(.result.results[] | select(.key == "delta#14") | .prs[0].repo) = "elsewhere"' "$kept_dir/output.json" >"$kept_dir/elsewhere.json"
check "record refuses a repository kogut.config.json does not name, and writes nothing" \
  'contains("not in kogut.config.json: elsewhere") and contains("nothing was recorded")' "$(record_at 2026-10-30T12:20:00Z "$kept_dir/elsewhere.json")"
echo '{"results": "none"}' >"$kept_dir/other.json"
check "record takes only the workflow's output" 'contains("is not the output of the kogut-agents workflow")' \
  "$(record_at 2026-10-30T12:20:00Z "$kept_dir/other.json")"
echo '{"refused": "args must be the plan", "results": [], "skipped": []}' >"$kept_dir/refused.json"
check "a plan the workflow refused leaves nothing to record" 'contains("nothing to record")' \
  "$(record_at 2026-10-30T12:20:00Z "$kept_dir/refused.json")"
check "and none of these wrote a record" '. == []' "$(kept_files)"
recorded_out="$(record_at 2026-10-30T12:20:00Z "$kept_dir/output.json")"
check "record writes each review that returned verdicts, and says what it left out" \
  'contains("recorded @opentelemetry/core@3.0.0: 2 PR(s)") and contains("recorded next@16.4.3: 1 PR(s)")
     and contains("not recorded next@16.4.3 delta#12: no verdict") and contains("not recorded delta#26: the reviewer returned no verdicts")
     and contains("5 review(s) recorded")' "$recorded_out"
check "one file per key, encoded, and nothing else" \
  '. == ["%2E.%2F..%2Fevil%408.3.5.json", "%40opentelemetry%2Fcore%403.0.0.json", "delta%2312.json", "delta%2314.json", "next%4016.4.3.json"]' \
  "$(kept_files)"
check "a key that would climb out of the store stays in it" '. == ["verdicts/%2E.%2F..%2Fevil%408.3.5.json"]' \
  "$(cd "$kept_root/.kogut" && find "$kept_dir" -name '*evil*' | sed "s|^$kept_root/.kogut/||" | jq -Rsc 'split("\n") | map(select(. != ""))')"
check "a record keeps the key, when it was judged, the breaking changes and each PR's verdict under the snapshot's fingerprint" \
  '. == {key: "@opentelemetry/core@3.0.0", judged_at: "2026-10-30T12:20:00Z", breaking: ["Resource is gone"], prs: [
     {repo: "alpha", number: 2, fingerprint: {repo: "alpha", number: 2, from: "2.12.0"}, verdict: "merge", affected: [], reason: "nothing it uses changed"},
     {repo: "delta", number: 11, fingerprint: {repo: "delta", number: 11, from: "2.12.0"}, verdict: "owner", affected: ["src/otel.ts: Resource"],
      reason: "nothing it uses changed"}]}' \
  "$(cat "$kept_store/%40opentelemetry%2Fcore%403.0.0.json")"
check "a verdict for a PR the review was not given is not recorded" '[.prs[] | "\(.repo)#\(.number)"] == ["alpha#3"]' \
  "$(cat "$kept_store/next%4016.4.3.json")"
check "a major's record keeps every update of its PR" \
  '.prs[0].fingerprint.updates | map(.package) == ["@opentelemetry/exporter-trace-otlp-http", "next", "typescript-eslint"]' \
  "$(cat "$kept_store/delta%2312.json")"
echo 'not json' >"$kept_store/broken.json"
echo '[1, 2]' >"$kept_store/list.json"
check "the next plan reuses each review with a verdict for every PR, ignores what it cannot read, and runs the rest" \
  '([.reused[].key] == ["../../evil@8.3.5", "@opentelemetry/core@3.0.0", "delta#12", "delta#14"])
     and ([.run[] | select(.role == "upgrade-reviewer") | .key] == ["delta#26", "next@16.4.3"])
     and (.reused[1] | .judged_at == "2026-10-30T12:20:00Z" and ([.verdicts[] | [.repo, .number, .url, .verdict]]
       == [["alpha", 2, "https://github.com/example/alpha/pull/2", "merge"], ["delta", 11, "https://github.com/example/delta/pull/11", "owner"]]))' \
  "$(kept_plan_at 2026-10-30T12:30:00Z)"
check "analyze reuses them too" '[.reused[].key] | length == 4' \
  "$(KOGUT_NOW=2026-10-30T12:30:00Z KOGUT_HOLD_FILE="$kept_dir/hold.json" "$kept_root/scripts/agent-plan.sh" analyze --state 2>&1)"
cp "$kept_root/kogut.config.json" "$kept_dir/config.json"
jq 'del(.policy.verdict_days)' "$kept_dir/config.json" >"$kept_root/kogut.config.json"
check "without policy.verdict_days agent-plan.sh reuses nothing" \
  '.reused == [] and ([.run[] | select(.role == "upgrade-reviewer")] | length == 6)' "$(kept_plan_at 2026-10-30T12:30:00Z)"
cp "$kept_dir/config.json" "$kept_root/kogut.config.json"
jq '.result' "$kept_dir/output.json" >"$kept_dir/result.json"
check "record takes the workflow's result alone too" 'contains("5 review(s) recorded")' "$(record_at 2026-10-30T12:25:00Z "$kept_dir/result.json")"
jq '(.result.results[] | select(.key == "delta#14") | .prs[0].fingerprint.updates[0].to) = "0.0.5"
    | (.result.results[] | select(.key == "delta#12") | .prs[0]) |= del(.fingerprint)
    | (.result.results[] | select(.key == "@opentelemetry/core@3.0.0") | .key) = "@opentelemetry/core@3.1.0"' \
  "$kept_dir/output.json" >"$kept_dir/moved.json"
echo '{"key": "x@1.0.0", "judged_at": "2026-10-01T00:00:00Z", "breaking": [], "prs": []}' >"$kept_store/x%401.0.0.json"
moved_out="$(record_at 2026-10-30T12:40:00Z "$kept_dir/moved.json")"
check "a PR that moved since the plan, or that the plan gave no fingerprint, is not recorded" \
  'contains("not recorded delta#14 delta#14: it changed since the plan") and contains("not recorded delta#12 delta#12: the plan carried no fingerprint")' \
  "$moved_out"
check "nor is a review whose key does not name its update" \
  'contains("not recorded @opentelemetry/core@3.1.0: the key does not name its update") and contains("2 review(s) recorded")' "$moved_out"
check "a record older than policy.verdict_days is removed, and one that cannot be read is left alone" \
  'contains("removed 1 record(s) judged more than 7 days ago")' "$moved_out"
check "and the store keeps the rest" \
  '. == ["%2E.%2F..%2Fevil%408.3.5.json", "%40opentelemetry%2Fcore%403.0.0.json", "broken.json", "delta%2312.json", "delta%2314.json", "list.json", "next%4016.4.3.json"]' \
  "$(kept_files)"
check "record takes nothing but its one command" 'contains("usage: verdicts.sh record")' \
  "$(KOGUT_NOW=2026-10-30T12:20:00Z "$kept_root/scripts/verdicts.sh" show 2>&1 | jq -Rs .)"
rm -rf "$kept_dir"

echo
echo "ideas"
idea_policy='{"max_open": 3, "per_run": 2}'
idea_defs='def idea: {key: "junit-retries", title: "Read retries from JUnit XML", kind: "feature", size: "M",
                    why: "Gradle users see no retries.", sketch: "Parse the reruns of `testcase`.", files: ["src/junit.ts"]};
           def mine($n; $state; $key): {number: $n, state: $state, author: {login: "app/kogut-agent"}, body: "x\n<!-- kogut-idea: \($key) -->"};
           def long($n): [range($n) | "x"] | join("");'
ideas_of() {
  jq -cn "$idea_defs [$1]" |
    jq -c --argjson existing "$(jq -cn "$idea_defs [${2:-}]")" --argjson policy "${3:-$idea_policy}" --arg app kogut-agent \
      -f scripts/ideas-out.jq 2>&1 || true
}
check "an idea goes out with its body rendered, signed and marked" \
  '.post | length == 1 and (.[0].body | contains("Gradle users see no retries.") and contains("**Sketch**")
     and contains("- `src/junit.ts`") and contains("Kind: feature. Size: M.") and contains("add the label `kogut-feature`")
     and endswith("<!-- kogut-idea: junit-retries -->"))' "$(ideas_of 'idea')"
check "at most per_run go out, and the rest says why" \
  '([.post[].key] == ["junit-retries", "second"]) and ([.skipped[] | [.key, (.why | startswith("no room: 0 of at most 3 ideas are open"))]] == [["third", true]])' \
  "$(ideas_of 'idea, idea + {key: "second"}, idea + {key: "third"}')"
check "open ideas count against max_open" '.open == 2 and .room == 1 and ([.post[].key] == ["junit-retries"])' \
  "$(ideas_of 'idea, idea + {key: "second"}' 'mine(1; "OPEN"; "x1"), mine(2; "OPEN"; "y1")')"
check "at the cap nothing goes out" '.room == 0 and .post == []' \
  "$(ideas_of 'idea' 'mine(1; "OPEN"; "x1"), mine(2; "OPEN"; "y1"), mine(3; "OPEN"; "z1")')"
check "a closed idea takes no room, and is never proposed again" \
  '.room == 2 and .post == [] and .skipped == [{key: "junit-retries", title: "Read retries from JUnit XML", why: "already proposed as #4"}]' \
  "$(ideas_of 'idea' 'mine(4; "CLOSED"; "junit-retries")')"
check "an issue someone else marked neither counts nor blocks" '.open == 0 and ([.post[].key] == ["junit-retries"])' \
  "$(ideas_of 'idea' 'mine(5; "OPEN"; "junit-retries") | .author.login = "mallory"')"
check "a second idea with the same key in one batch is skipped" \
  '([.post[].title] == ["Read retries from JUnit XML"]) and ([.skipped[].why] == ["a second idea with the same key"])' \
  "$(ideas_of 'idea, idea + {title: "Other"}')"
check "without policy.ideas nothing goes out" '.post == [] and .skipped[0].why == "policy.ideas is not set"' \
  "$(ideas_of 'idea' '' 'null')"
check "each field is checked" \
  '[.skipped[].why] == ["the key is not a slug", "the title is not one line of up to 80 characters",
     "the title is not one line of up to 80 characters", "the kind is not one of feature, tests, ci, dx, docs, refactor",
     "the size is not S, M or L", "why is empty or longer than 1500 characters",
     "the sketch is empty or longer than 3000 characters", "files is not a list of up to 20 paths",
     "files is not a list of up to 20 paths", "an idea is an object"] and .post == []' \
  "$(ideas_of 'idea + {key: "Bad Key"}, idea + {title: "two\nlines"}, idea + {title: long(81)}, idea + {kind: "chore"},
               idea + {size: "XL"}, idea + {why: "  "}, idea + {sketch: long(3001)}, idea + {files: "src"},
               idea + {files: ["a b.ts"]}, "text"')"
check "an idea carries no HTML comment, which could forge a marker or hide the footer" \
  '[.skipped[].why] == ["it carries an HTML comment, which would hide the rest of the issue",
     "it carries an HTML comment, which would hide the rest of the issue"]' \
  "$(ideas_of 'idea + {sketch: "x <!-- kogut-plan -->"}, idea + {why: "Note <!-- todo"}')"
check "an idea leaves no code fence open" '[.skipped[].why] == ["it leaves a code fence open"] and ([.post[].key] == ["second"])' \
  "$(ideas_of 'idea + {sketch: "```sh\nnpm test"}, idea + {key: "second", sketch: "```sh\nnpm test\n```"}')"
check "backticks across fields, lines or an escape hide no mention" \
  '[.skipped[].why] | length == 5 and all(. == "it mentions someone with @: a package name goes in backticks")' \
  "$(ideas_of 'idea + {title: "Add `x", why: "@octocat here", sketch: "y`"}, idea + {why: "Run `npm test\n\n@octocat\n\nthen `x"},
               idea + {why: "\\`a @octocat`"}, idea + {why: "see `@octocat"}, idea + {why: "thanks.@octocat"}')"
check "an idea mentions nobody, and a package in backticks or an address is no mention" \
  '([.skipped[] | [.key, .why]] == [["junit-retries", "it mentions someone with @: a package name goes in backticks"]]) and ([.post[].key] == ["second"])' \
  "$(ideas_of 'idea + {why: "ask @someone"}, idea + {key: "second", why: "uses `@types/node`, and mail goes to a@example.com", files: ["packages/@scope/x.ts"]}')"
check "the ideas must be a list" 'contains("the ideas must be a list")' \
  "$(jq -n '{}' | jq --argjson existing '[]' --argjson policy "$idea_policy" --arg app kogut-agent -f scripts/ideas-out.jq 2>&1 | jq -Rs .)"

scouts_of() { jq -cn '{mode: "ideas", policy: {max_open: 3, per_run: 2}, limit: 3} + ('"$1"')' | jq -c -f scripts/agent-plan.jq; }
check "a repository with room gets a scout, with its room" \
  '[.run[] | [.role, .repo, .room, .writes]] == [["scout", "a", 2, false], ["scout", "b", 1, false]] and .waiting == []' \
  "$(scouts_of '{repos: [{name: "a", enabled: true, open: 0}, {name: "b", enabled: true, open: 2}]}')"
check "a scout waits at the cap, on hold, without the App, unread or outside the feature lane, and says why" \
  '.run == [] and ([.waiting[] | [.repo, .why]] == [["c", "3 ideas are open, the most policy.ideas allows"],
     ["d", "takes no features: policy.feature.repos does not name it"], ["e", "on hold"],
     ["f", "the kogut App is not installed on f"], ["g", "the open kogut-idea issues could not be read"]])' \
  "$(scouts_of '{repos: [{name: "c", enabled: true, open: 3}, {name: "d", enabled: false, open: 0},
     {name: "e", enabled: true, held: "on hold since x", open: 0}, {name: "f", enabled: true, missing: "the kogut App is not installed on f", open: 0},
     {name: "g", enabled: true, error: "the open kogut-idea issues could not be read", open: 0}]}')"
check "without policy.ideas no scout runs" '.run == [] and .waiting[0].why == "policy.ideas is not set"' \
  "$(scouts_of '{policy: null, repos: [{name: "a", enabled: true, open: 0}]}')"
check "a scout's room stops at 10, the most the workflow takes" '.run[0].room == 10' \
  "$(scouts_of '{policy: {max_open: 50, per_run: 20}, repos: [{name: "a", enabled: true, open: 0}]}')"
check "the other modes plan no scouts" '[.run[].role, .waiting[].role] | index("scout") == null' \
  "$(plan_of '{mode: "sweep", repos: '"$every"', holds: {}, busy: {}, limit: 3}')"

scout_dir="$(mktemp -d)"
mkdir "$scout_dir/bin"
cp -R scripts kogut.config.json "$scout_dir/"
cat >>"$scout_dir/scripts/lib.sh" <<'EOF'
kogut_app_missing() { [ "$1" = restful-booker-api-testing ] || return 1; echo "the kogut App is not installed on $1"; }
EOF
cat >"$scout_dir/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"repos/AKogut/flakemetry/issues?state=open&labels=kogut-idea&creator=kogut-agent%5Bbot%5D"*) printf '1\n2\n3\n' ;;
  *"repos/AKogut/playwright-ecommerce-framework/issues"*) exit 1 ;;
esac
EOF
chmod +x "$scout_dir/bin/gh"
echo '{"repos": {"ai-flaky-test-triage": {"since": "2026-12-01"}}}' >"$scout_dir/hold.json"
scout_plan() { KOGUT_HOLD_FILE="$scout_dir/hold.json" PATH="$scout_dir/bin:$PATH" "$scout_dir/scripts/agent-plan.sh" ideas "$@" 2>&1 | jq -Rs .; }
check "agent-plan.sh ideas reads each repository in the feature lane, and plans a scout where there is room" \
  'fromjson | ([.run[] | [.repo, .room]] == [["mobile-task-manager-automation", 2]])
     and ([.waiting[] | [.repo, .why]] == [["ai-agentic-workflow", "takes no features: policy.feature.repos does not name it"],
       ["ai-flaky-test-triage", "on hold"], ["ephemeral-k8s-test-envs", "takes no features: policy.feature.repos does not name it"],
       ["flakemetry", "3 ideas are open, the most policy.ideas allows"],
       ["playwright-ecommerce-framework", "the open kogut-idea issues could not be read"],
       ["restful-booker-api-testing", "the kogut App is not installed on restful-booker-api-testing"]])' "$(scout_plan)"
check "it plans only the repositories named" 'fromjson | [.run[].repo, .waiting[].repo] == ["flakemetry"]' "$(scout_plan flakemetry)"
check "it never plans from the snapshot" 'contains("never the snapshot")' "$(scout_plan --state)"
check "and takes only repositories kogut watches" 'contains("is not in kogut.config.json")' "$(scout_plan elsewhere)"
rm -rf "$scout_dir"

propose_dir="$(mktemp -d)"
mkdir -p "$propose_dir/bin" "$propose_dir/.kogut/outbox/ideas"
cp -R scripts kogut.config.json "$propose_dir/"
cat >>"$propose_dir/scripts/lib.sh" <<'EOF'
kogut_app_token() { echo test-token; }
kogut_scan() { cat >/dev/null; }
EOF
cat >"$propose_dir/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "${GH_TOKEN:-no-token} $(tr '\n' ' ' <<<"$*")" >>"$GH_LOG"
case "$*" in
  "api --paginate repos/AKogut/"*"/issues?state=all&labels=kogut-idea&creator=kogut-agent%5Bbot%5D&per_page=100 "*)
    jq -cn '{number: 4, state: "closed", author: {login: "kogut-agent[bot]"}, body: "<!-- kogut-idea: old-idea -->"},
            {number: 5, state: "open", author: {login: "kogut-agent[bot]"}, body: "<!-- kogut-idea: open-idea -->"}' ;;
  "api repos/"*"/labels/"*) exit 1 ;;
  "api -X POST repos/"*"/issues --input -"*) cat >>"$GH_BODIES"; echo '#7 https://github.test/7' ;;
esac
EOF
chmod +x "$propose_dir/bin/gh"
jq -n "$idea_defs"' [idea + {key: "old-idea"}, idea + {key: "new-one"}, idea + {key: "another"}, idea + {key: "third"}]' \
  >"$propose_dir/.kogut/outbox/ideas/flakemetry.json"
propose() {
  : >"$propose_dir/gh.log"
  : >"$propose_dir/bodies"
  GH_LOG="$propose_dir/gh.log" GH_BODIES="$propose_dir/bodies" KOGUT_HOLD_FILE="${HOLD:-/nonexistent}" PATH="$propose_dir/bin:$PATH" \
    "$propose_dir/scripts/propose-ideas.sh" "$@" 2>&1 | jq -Rs .
}
check "a dry run shows what would go out and what is skipped, and sends nothing" \
  'contains("2 idea(s) for https://github.com/AKogut/flakemetry") and contains("1 open, room for 2") and contains("--- Read retries")
     and contains("skipped old-idea: already proposed as #4") and contains("skipped third: no room") and contains("not sent: --dry-run")' \
  "$(propose flakemetry --dry-run)"
check "and leaves the outbox and GitHub alone" '.outbox and .posts == 0' \
  "$(jq -n --argjson outbox "$(if [ -s "$propose_dir/.kogut/outbox/ideas/flakemetry.json" ]; then echo true; else echo false; fi)" \
     --argjson posts "$(grep -c POST "$propose_dir/gh.log" || true)" '{$outbox, $posts}')"
propose_out="$(propose flakemetry)"
check "a real run proposes the ideas with room, as the App" \
  '([scan("proposed #7 https://github.test/7: ")] | length == 2) and contains("skipped old-idea: already proposed as #4")' "$propose_out"
check "every write carries the App's token" \
  'split("\n") | map(select(contains("POST"))) | length == 3 and all(startswith("test-token "))' "$(jq -Rs . "$propose_dir/gh.log")"
check "each issue carries kogut-idea and nothing else" \
  '[.[] | .labels] == [["kogut-idea"], ["kogut-idea"]] and ([.[] | .body | endswith("<!-- kogut-idea: new-one -->") or endswith("<!-- kogut-idea: another -->")] | all)' \
  "$(jq -s . "$propose_dir/bodies")"
check "the outbox is filed away once sent, with only what was skipped" '. == ["old-idea", "third"]' \
  "$(jq -c '[.[].key]' "$propose_dir/.kogut/sent/"*-ideas-flakemetry.json)"
check "and is gone from the outbox" '. == true' \
  "$(if [ ! -e "$propose_dir/.kogut/outbox/ideas/flakemetry.json" ] && ls "$propose_dir/.kogut/sent/"*-ideas-flakemetry.json >/dev/null 2>&1; then echo true; else echo false; fi)"
check "a run with nothing to send says so" 'contains("no ideas to propose")' "$(propose flakemetry)"
check "a repository outside the feature lane takes no ideas" 'contains("ai-agentic-workflow takes no ideas")' \
  "$(propose ai-agentic-workflow --dry-run)"
echo '{"repos": {"flakemetry": {"since": "2026-12-01"}}}' >"$propose_dir/hold.json"
check "a hold stops it, dry runs included" 'contains("flakemetry is on hold since 2026-12-01")' \
  "$(HOLD="$propose_dir/hold.json" propose flakemetry --dry-run)"
rm -rf "$propose_dir"
check "proposing ideas needs approval" '.permissions.ask | index("Bash(./scripts/propose-ideas.sh:*)") != null' "$(cat .claude/settings.json)"
check "the config proposes ideas, a few at a time" '.policy.ideas.max_open > 0 and .policy.ideas.per_run > 0' "$(cat kogut.config.json)"

echo
echo "hold"
hold_dir="$(mktemp -d)"
hold_file="$hold_dir/hold.json"
held_out() { KOGUT_HOLD_FILE="$hold_file" bash -c 'source scripts/lib.sh; if why="$(kogut_held "$1")"; then echo "held: $why"; else echo free; fi' _ "$1" 2>&1 | jq -Rs .; }
check "no file means no hold" '. == "free\n"' "$(held_out flakemetry)"
printf '{"repos":{"flakemetry":{"since":"2026-11-03T10:00:00Z","reason":"my work"}}}' >"$hold_file"
check "a repository on hold says since when and why" \
  '. == "held: on hold since 2026-11-03T10:00:00Z: my work\n"' "$(held_out flakemetry)"
check "the others are free" '. == "free\n"' "$(held_out mobile-task-manager-automation)"
for broken in '' 'not json' '[]' '{"repos":[]}' '{"other":{}}' '{"repos":{}} {"repos":{}}'; do
  printf '%s' "$broken" >"$hold_file"
  check "a hold file reading '$broken' holds everything" 'startswith("held: on hold, because the hold file cannot be read")' "$(held_out flakemetry)"
done
rm -f "$hold_file"
mkdir "$hold_file"
check "a directory in its place holds everything" 'startswith("held: on hold, because")' "$(held_out flakemetry)"
rmdir "$hold_file"
ln -s "$hold_dir/nowhere" "$hold_file"
check "a broken link holds everything" 'startswith("held: on hold, because")' "$(held_out flakemetry)"
rm -f "$hold_file"

hold() { KOGUT_HOLD_FILE="$hold_file" ./scripts/hold.sh "$@" 2>&1 | jq -Rs .; }
check "on names one repository, with its reason" \
  'startswith("flakemetry: on hold since ") and endswith(": building\n")' "$(hold on flakemetry --reason building)"
check "the rest stays free" 'contains("mobile-task-manager-automation: not on hold") and contains("flakemetry: on hold since")' "$(hold status)"
check "off lifts it" '. == "flakemetry: not on hold\n"' "$(hold off flakemetry)"
check "on with no repository holds all of them" \
  '[split("\n")[] | select(. != "")] | length == '"$(jq '.repos | length' kogut.config.json)"' and all(.[]; contains(": on hold since "))' "$(hold on)"
check "off with one repository leaves the others on hold" \
  'contains("flakemetry: on hold") and contains("mobile-task-manager-automation: not on hold")' \
  "$(hold off mobile-task-manager-automation >/dev/null; hold status)"
check "off with no repository lifts them all" \
  '[split("\n")[] | select(. != "")] | length == '"$(jq '.repos | length' kogut.config.json)"' and all(.[]; contains(": not on hold"))' "$(hold off)"
check "a repository outside the config is refused" 'contains("is not in kogut.config.json")' "$(hold on nowhere)"
printf 'broken' >"$hold_file"
check "a hold file that cannot be read is not overwritten" 'contains("cannot be read")' "$(hold off)"
check "and it is left as it was" '. == "broken"' "$(jq -Rs . <"$hold_file")"
rm -f "$hold_file"

printf '{"repos":{"flakemetry":{"since":"2026-11-03T10:00:00Z","reason":"my work"}}}' >"$hold_file"
refused() { KOGUT_HOLD_FILE="$hold_file" "$@" 2>&1 | jq -Rs .; }
for call in \
  'merge-dependabot.sh flakemetry 1' \
  'merge-dependabot.sh flakemetry 1 --dry-run' \
  'dependabot-command.sh flakemetry 1 rebase' \
  'run-workflow.sh flakemetry .github/workflows/ci.yml dispatch' \
  'open-fix-pr.sh flakemetry some-fix' \
  'update-fix-pr.sh flakemetry some-fix' \
  'task-reply.sh flakemetry 1' \
  'task-reply.sh flakemetry 1 --plan' \
  'dismiss-alert.sh flakemetry x package-lock.json --reason not_used --comment y' \
  'prune-branches.sh flakemetry --dry-run'; do
  # shellcheck disable=SC2086 # the call is split on purpose
  check "a hold stops $call" 'contains("flakemetry is on hold since") and contains("Nothing was done")' "$(refused ./scripts/$call)"
done
rm -rf "$hold_dir"

check "merge-dependabot.sh refuses --head with a list" 'contains("--head takes one PR")' \
  "$(KOGUT_HOLD_FILE=/nonexistent ./scripts/merge-dependabot.sh flakemetry 1 2 --head aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa 2>&1 | jq -Rs .)"
check "merge-dependabot.sh refuses a --head that is not a commit id" 'contains("--head takes a full commit id")' \
  "$(KOGUT_HOLD_FILE=/nonexistent ./scripts/merge-dependabot.sh flakemetry 1 --head abc 2>&1 | jq -Rs .)"

digest_full() {
  jq -cn 'def quiet: {name: "r", url: "https://example/r", ci_failing: [], dependabot_prs: [], kogut_prs: [],
            tasks: [], other_prs: [], workflows_disabled: [], hygiene_issues: []};
          '"$1" | jq -c -f scripts/digest.jq
}
check "the digest says a repository is on hold, without changing the colour" \
  '.[0] | .status == "green" and (.text | contains("**On hold:** since 2026-11-03: my work") and contains("Nothing needs you."))' \
  "$(digest_full '{repos: [quiet], holds: {r: "on hold since 2026-11-03: my work"}}')"
check "the digest stays quiet about a hold on another repository" \
  '.[0].text | contains("On hold") | not' "$(digest_full '{repos: [quiet], holds: {other: "on hold since x"}}')"
check "the digest lists today's auto-merges for its repository, without changing the colour" \
  '.[0] | .status == "green" and (.text | contains("**Auto-merged:** [#1](https://example/r/pull/1), [#2](https://example/r/pull/2)") and contains("Nothing needs you.") and (contains("#3") | not))' \
  "$(digest_full '{repos: [quiet], auto_merged: [{repo: "r", pr: 1, outcome: "merged"}, {repo: "r", pr: 2, outcome: "merged"}, {repo: "other", pr: 3, outcome: "merged"}]}')"
check "the digest lists refusals, with why" \
  '.[0].text | contains("**Auto-merge refused:**\n- [#4](https://example/r/pull/4): checks are red") and (contains("Auto-merged") | not) and (contains("Nothing needs you.") | not)' \
  "$(digest_full '{repos: [quiet], auto_merged: [{repo: "r", pr: 4, outcome: "refused", reason: "checks are red"}]}')"
check "the digest says the merges are the only change, and otherwise that it changed nothing" \
  '(.[0].text | startswith("*Daily digest: the merges below are all kogut changed.*"))
   and (.[1].text | startswith("*Daily digest: read-only, nothing was changed.*"))' \
  "$(digest_full '{repos: [quiet, (quiet + {name: "s"})], auto_merged: [{repo: "r", pr: 1, outcome: "merged"}, {repo: "s", pr: 2, outcome: "refused", reason: "x"}]}')"
check "a later merge settles an earlier refusal of the same PR" \
  '.[0].text | contains("**Auto-merged:** [#1]") and (contains("refused") | not)' \
  "$(digest_full '{repos: [quiet], auto_merged: [{repo: "r", pr: 1, outcome: "refused", reason: "x"}, {repo: "r", pr: 1, outcome: "merged"}]}')"
check "the digest works without holds or records" '.[0].status == "green"' "$(digest_full '{repos: [quiet]}')"

echo
echo "issues.sh, a real run"
# --dry-run skips the writes and the steps around them, so a bug there goes
# unseen. This runs a copy of the scripts with the collection, the App's token
# and gh faked, so nothing reaches GitHub or reads the App's key.
issues_dir="$(mktemp -d)"
issues_log="$issues_dir/gh.log"
: >"$issues_log"
mkdir "$issues_dir/bin"
cp -R scripts kogut.config.json "$issues_dir/"
echo 'kogut_app_token() { echo test-token; }' >>"$issues_dir/scripts/lib.sh"
cat >"$issues_dir/scripts/collect.sh" <<'EOF'
#!/usr/bin/env bash
jq -cn '{key: "secrets:age", kind: "secrets", auto: true, title: "Secrets: X", slug: "secrets-age",
         facts: {warn_days: 80, secrets: [{name: "X", updated_at: "2026-01-01T00:00:00Z", age_days: 100}]}} as $f
  | {repos: [$ARGS.positional[] | {name: ., error: null, findings: [$f]}]}' --args "$@"
EOF
cat >"$issues_dir/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "${GH_TOKEN:-no-token} $(tr '\n' ' ' <<<"$*")" >>"$GH_LOG"
case "$*" in
  *"issues?state=open"*) echo '[]' ;;
  "api repos/"*"/labels/"*) exit 1 ;;
  "api -X POST repos/"*"/issues --input -"*) cat >/dev/null; echo '#1 https://github.test/1' ;;
esac
EOF
chmod +x "$issues_dir/bin/gh"
issues_status=0
issues_out="$(GH_LOG="$issues_log" KOGUT_HOLD_FILE=/nonexistent PATH="$issues_dir/bin:$PATH" \
  "$issues_dir/scripts/issues.sh" mobile-task-manager-automation ephemeral-k8s-test-envs 2>&1)" || issues_status=$?
check "a real run finishes and opens the issue in each repository" \
  '.status == 0 and ([.out | scan("opened #1")] | length == 2)' \
  "$(jq -cn --argjson status "$issues_status" --arg out "$issues_out" '{$status, $out}')"
check "the feature label is asked for only where features are on" \
  'contains("mobile-task-manager-automation/labels/kogut-feature") and (contains("ephemeral-k8s-test-envs/labels/kogut-feature") | not)' \
  "$(jq -Rs . "$issues_log")"
check "every call carries the App's token" \
  'split("\n") | map(select(. != "")) | length > 0 and all(startswith("test-token "))' \
  "$(jq -Rs . "$issues_log")"
rm -rf "$issues_dir"

echo
echo "alerts no open PR fixes"
uncovered="$(KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq tests/fixtures/uncovered.json)"
check "a group across several directories covers nothing, even an alert its update moves out of range" \
  'repo("split") | .alerts.uncovered == ["undici"]
   and (.dependabot_prs[0] | .directory == null and .fixes == [])' "$uncovered"
check "kogut takes on its alerts issue while an alert is in no PR's fixes[]" \
  'task("split"; 50) | .auto and .needs == "start" and .finding' "$uncovered"
check "the same update in one named directory fixes the alert, and kogut leaves the issue alone" \
  'repo("single") | .alerts.uncovered == [] and .tasks == []
   and (.dependabot_prs[0] | .fixes) == [{package: "undici", severity: "high", count: 1, alerts: [1]}]' "$uncovered"
check "fixes[] names the alerts it fixes, and a range it leaves open keeps the package uncovered" \
  '(pr("ranges"; 1) | .fixes) == [{package: "brace-expansion", severity: "high", count: 1, alerts: [1]}]
   and (repo("ranges") | .alerts.uncovered | index("brace-expansion") != null)' "$uncovered"
check "a fix in one directory leaves the package uncovered in another" \
  '(pr("ranges"; 2) | .fixes[0].alerts) == [3] and (repo("ranges") | .alerts.uncovered | index("ms") != null)' "$uncovered"
check "an alert without a number is never covered" \
  '(pr("ranges"; 3) | .fixes[0].alerts) == [null] and (repo("ranges") | .alerts.uncovered | index("qs") != null)' "$uncovered"
check "a critical alert a PR fixes is covered, and the finding lists the rest worst first" \
  'repo("ranges") | .alerts.uncovered == ["brace-expansion", "ms", "qs"]
   and (.findings[] | select(.key == "alerts") | .facts.uncovered) == ["brace-expansion", "ms", "qs"]' "$uncovered"
# On stuck, Dependabot said it cannot update css-what in both its directories,
# ws in the root while its medium alert is in app/, minimatch and nanoid only at
# low, and qs, which a PR fixes, as one fixes nanoid. Of the low alerts, css-what
# shares its manifest with a medium one, and lodash has no word from Dependabot.
# glob (medium) and yaml (low) were raised after Dependabot's word on them, and
# lodash-old has a word but no alert.
check "a medium alert Dependabot cannot update in its directory is uncovered, and no other medium or low one" \
  'repo("stuck") | .alerts.uncovered == ["css-what"] and .alerts.not_possible_status == "ok"' "$uncovered"
check "Dependabot's word counts only for an open alert raised before it" \
  'repo("stuck") | .alerts.not_possible == [{package: "css-what", directory: "/"}, {package: "minimatch", directory: "/"},
     {package: "nanoid", directory: "/"}, {package: "qs", directory: "/"}, {package: "ws", directory: "/"},
     {package: "css-what", directory: "/examples/wdio9"}]
   and (.alerts.uncovered | index("glob") | not) and ([.alerts.dismissable[].package] | index("yaml") | not)' "$uncovered"
check "and an alert whose date is unknown, as in a snapshot from before it was read, matches no word" \
  '.repos[0].alerts | .uncovered == [] and .dismissable == [] and .not_possible == []' \
  "$(jq '.repos = [.repos[] | select(.name == "stuck") | .alerts.items |= map(del(.created_at))]' \
       tests/fixtures/uncovered.json | KOGUT_NOW=2026-10-30T12:00:00Z jq -c -f scripts/signals.jq)"
check "only medium alerts kogut takes on make the finding, under a title that says so" \
  'repo("stuck") | [.findings[] | select(.key == "alerts")] == [{key: "alerts", kind: "alerts", auto: true,
     title: "Security: medium Dependabot alerts Dependabot cannot update",
     facts: {by_severity: {medium: 5, low: 6},
       packages: [{package: "css-what", severity: "medium", count: 3, patched: ["8.1.0"], url: "https://example.com/stuck/security/dependabot/2"}],
       uncovered: ["css-what"],
       not_possible: [{package: "css-what", directory: "/"}, {package: "css-what", directory: "/examples/wdio9"}]},
     slug: "alerts"}]' "$uncovered"
check "a low alert Dependabot cannot update, alone in its manifest and in no PR, may be proposed for dismissal" \
  'repo("stuck") | .alerts.dismissable == [
     {package: "minimatch", manifest: "package-lock.json", count: 1, alerts: [4], url: "https://example.com/stuck/security/dependabot/4"},
     {package: "ws", manifest: "package-lock.json", count: 1, alerts: [6], url: "https://example.com/stuck/security/dependabot/6"}]' "$uncovered"
check "and such an alert alone opens no finding and no task" \
  '.repos[0] | (.alerts.dismissable | length) == 1 and .findings == [] and .tasks == []' \
  "$(jq '.repos = [.repos[] | select(.name == "stuck") | .alerts.items |= map(select(.number == 4)) | .kogut_issues = []]' \
       tests/fixtures/uncovered.json | KOGUT_NOW=2026-10-30T12:00:00Z jq -c -f scripts/signals.jq)"
# The digest and the summary on a repository whose only news is two such low
# alerts, one with a package and a manifest outside plain characters.
da_in="$(jq -cn '{repos: [{name: "r", url: "https://example/r", ci_failing: [], dependabot_prs: [], kogut_prs: [], tasks: [], other_prs: [],
  workflows_disabled: [], hygiene_issues: [], alerts: {by_severity: {low: 2}, dismissable: [
    {package: "minimatch", manifest: "app/package-lock.json", count: 1, alerts: [4], url: "https://example/r/security/dependabot/4"},
    {package: "bad`name", manifest: "x y/package-lock.json", count: 2, alerts: [5, 6], url: "https://example/r/security/dependabot/5"}]}}]}')"
da_digest="$(jq -c -f scripts/digest.jq <<<"$da_in")"
check "the digest lists the low alerts Dependabot cannot update, naming only plain packages and manifests, and turns yellow" \
  '.[0].status == "yellow" and (.[0].text | contains("**Low alerts Dependabot cannot update, to dismiss or keep:**\n- [1 low alert for `minimatch`](https://example/r/security/dependabot/4) in `app/package-lock.json`\n- [2 low alerts for a package](https://example/r/security/dependabot/5)")
     and (contains("Nothing needs you") | not) and (contains("bad") | not))' "$da_digest"
check "and the summary lists them under what waits for the owner" \
  '.text | contains("**Waits for you**\n- r [1 low alert for `minimatch`](https://example/r/security/dependabot/4) in `app/package-lock.json`: Dependabot cannot update it, so dismiss it or keep it\n- r [2 low alerts for a package](https://example/r/security/dependabot/5): Dependabot cannot update it, so dismiss it or keep it")' \
  "$(jq -c --argjson reports "$da_digest" -f scripts/summary.jq <<<"$da_in")"
check "kogut takes on its alerts issue for a medium alert Dependabot cannot update" \
  'task("stuck"; 60) | .auto and .needs == "start" and .finding' "$uncovered"
check "without Dependabot's word, as in a snapshot from before it was read, a medium alert stays with the owner" \
  'repo("unread") | .alerts.uncovered == [] and .findings == [] and .alerts.not_possible_status == null' "$uncovered"
check "the issue names the directories Dependabot cannot update" \
  '.[0] | .action == "open" and (.body | contains("- **css-what**: medium, 3 alerts, fixed in 8.1.0")
     and contains("\n- Dependabot cannot update **css-what** in `/`, `/examples/wdio9`"))' \
  "$(jq -c -n -L scripts --argjson d "$(jq -c '.repos[] | select(.name == "stuck")' <<<"$uncovered")" \
    'include "issues"; plan($d; []; {}; "2026-10-30"; "https://example.com/kogut")')"

echo
echo "Dependabot runs, as dependabot-run.jq reads their titles"
dr_of() { jq -cn --arg t "$1" '{"1": [{id: 1, title: $t}]}' | jq -c -f scripts/dependabot-run.jq | jq -c '.["1"][0]'; }
check "a security update names its ecosystem, directory and one package, and the title is dropped" \
  '. == {id: 1, update: {ecosystem: "npm_and_yarn", directory: "/examples/reporter-smoke/wdio9", packages: ["css-what"]}}' \
  "$(dr_of 'npm_and_yarn in /examples/reporter-smoke/wdio9 for css-what - Update #1788038609')"
check "the root reads as /, written / or /." \
  '[.[].update.directory] == ["/", "/"]' \
  "$(printf '%s\n' "$(dr_of 'npm_and_yarn in /. for css-what - Update #1')" "$(dr_of 'npm_and_yarn in / for zod - Update #2')" | jq -cs .)"
check "a version update names every package, scoped ones included" \
  '.update.packages == ["@trpc/server", "next", "@anthropic-ai/sdk"]' \
  "$(dr_of 'npm_and_yarn in / for @trpc/server, next, @anthropic-ai/sdk - Update #3')"
check "a title of any other form, or with a name outside plain characters, names nothing" \
  '[.[].update] == [null, null, null, null]' \
  "$(printf '%s\n' "$(dr_of 'Dependabot Updates')" "$(dr_of 'npm_and_yarn in / for a`b - Update #4')" \
     "$(dr_of 'npm_and_yarn in /../x for a - Update #5')" "$(dr_of 'npm_and_yarn in / for css-what - Update #6 extra')" | jq -cs .)"

echo
echo "which jobs of a failed run are read"
# run-cause.sh against a fake gh that answers from tests/fixtures/run-cause.json
# and writes down every request, so the test sees which jobs were read.
rc_dir="$(mktemp -d)"
mkdir "$rc_dir/bin"
cat >"$rc_dir/bin/gh" <<'EOF'
#!/usr/bin/env bash
method=GET path="" filter=""
while [ $# -gt 0 ]; do
  case "$1" in
    --method) method="$2"; shift ;;
    --jq) filter="$2"; shift ;;
    repos/*) path="$1" ;;
  esac
  shift
done
echo "$method $path" >>"$RC_LOG"
id="$(sed -E 's#^.*/(runs|check-runs|jobs)/([0-9]+)/.*$#\2#' <<<"$path")"
job="$(jq -c --argjson id "$id" 'first(.runs[].jobs[] | select(.id == $id)) // null' "$RC_FIXTURE")"
case "$path" in
  */actions/runs/*/jobs*) out="$(jq -c --arg id "$id" '{jobs: .runs[$id].jobs}' "$RC_FIXTURE")" ;;
  */annotations*)
    if [ "$(jq -r '.annotations' <<<"$job")" = unreadable ]; then echo "gh: HTTP 502" >&2; exit 1; fi
    out="$(jq -c '.annotations' <<<"$job")" ;;
  */logs)
    if [ "$(jq -r '.expired // false' <<<"$job")" = true ]; then echo "gh: HTTP 410" >&2; exit 1; fi
    if [ "$method" = HEAD ]; then printf 'HTTP/2.0 200 OK\nContent-Length: %s\n\n' "$(jq -r '.size' <<<"$job")"; exit 0; fi
    jq -j '.log' <<<"$job"
    exit 0 ;;
  *) echo "gh: unexpected $path" >&2; exit 1 ;;
esac
if [ -n "$filter" ]; then jq -c "$filter" <<<"$out"; else printf '%s\n' "$out"; fi
EOF
chmod +x "$rc_dir/bin/gh"
# Two more runs, of 21 and of 20 emulators that never booted.
jq '.runs["1006"].jobs = [range(21) | {id: (1600 + .), conclusion: "failure", steps: [{name: "Run E2E", conclusion: "failure"}],
      annotations: [{annotation_level: "failure", message: "Timeout waiting for emulator to boot."}], size: 1000, log: ""}]
    | .runs["1007"].jobs = (.runs["1006"].jobs[:20] | map(.id += 100))' \
  tests/fixtures/run-cause.json >"$rc_dir/fixture.json"
# rc_of <run>: how run-cause.sh exited, what it answered, and its requests in order.
rc_of() {
  local out status=0
  : >"$rc_dir/calls"
  out="$(RC_FIXTURE="$rc_dir/fixture.json" RC_LOG="$rc_dir/calls" PATH="$rc_dir/bin:$PATH" \
    ./scripts/run-cause.sh ephemeral-k8s-test-envs "$1" 2>/dev/null)" || status=$?
  jq -cn --argjson status "$status" --arg out "$out" --rawfile calls "$rc_dir/calls" \
    '{status: $status, cause: ($out | fromjson? // $out), calls: ($calls | split("\n") | map(select(. != "")))}'
}
# The jobs whose annotations were read, whose log size was asked, and whose log was read.
rc_helpers='
  def job_ids($p): [.calls[] | select(test($p)) | split("?")[0] | split("/")[-2] | tonumber];
  def annotations: job_ids("^GET .*/annotations");
  def sizes: job_ids("^HEAD ");
  def logs: job_ids("^GET .*/logs$");
'
rc_check() { check "$1" "$rc_helpers $2" "$3"; }
rc_check "all five cluster jobs of a kind outage are read, one per failed step first, and explain the run" \
  '.status == 0 and .cause == {kind: "external", signature: "kind-download-corrupt"}
     and logs == [129049947117, 129049947166, 129049947133, 129049947152, 129049947254]' \
  "$(rc_of 42583637532)"
rc_check "the first job nothing explains ends the reading" \
  '.cause == {kind: "unknown", signature: null} and logs == [1101, 1103] and (sizes | index(1102) == null)' \
  "$(rc_of 1001)"
rc_check "a refused token in any job's annotations is the answer, and no log is read" \
  '.cause == {kind: "credentials", signature: "github-bad-credentials"}
     and (annotations | sort) == [1201, 1202, 1203, 1204] and sizes == [] and logs == []' \
  "$(rc_of 1002)"
rc_check "a job its annotations explain has no log read, and a timed-out job is read" \
  '.cause.kind == "infra" and sizes == [1302] and logs == [1302]' \
  "$(rc_of 1003)"
rc_check "the logs of one run stay within three at the limit" \
  '.status == 0 and .cause.kind == "unknown" and sizes == [1401, 1402, 1403, 1404] and logs == [1401, 1402, 1403]' \
  "$(rc_of 1004)"
rc_check "a log too big to read leaves the run unknown, and nothing after it is read" \
  '.status == 0 and .cause.kind == "unknown" and sizes == [1501] and logs == []' \
  "$(rc_of 1005)"
rc_check "past 20 failed jobs the run is unknown and no log is read, and 20 are all read" \
  '(.[0] | .cause.kind == "unknown" and (annotations | length) == 20 and sizes == [])
     and (.[1] | .cause == {kind: "infra", signature: "android-emulator-boot-timeout"} and (annotations | length) == 20)' \
  "$(jq -cs . <<<"$(rc_of 1006) $(rc_of 1007)")"
rc_check "an expired log is an answer to keep, and a failed read is not" \
  '(.[0] | .status == 0 and .cause.kind == "unknown")
     and (.[1] | .status == 3 and .cause.signature == "registry-pull-refused")' \
  "$(jq -cs . <<<"$(rc_of 1008) $(rc_of 1009)")"
rc_check "a run with no failed job reads nothing past its list of jobs" \
  '.status == 0 and .cause == {kind: "unknown", signature: null} and (.calls | length) == 1' \
  "$(rc_of 1010)"
rm -rf "$rc_dir"

echo
echo "the same update across repositories"
su_fixture=tests/fixtures/shared-updates.json
su="$(KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq "$su_fixture")"
su_helpers='def shared($p; $to): .shared_updates[] | select(.package == $p and .to == $to);
  def carriers($p; $to): [shared($p; $to).prs[] | "\(.repo)#\(.number) \(.directory)"];'
su_check() { check "$1" "$su_helpers $2" "$su"; }
su_check "one package to one version in several repositories is one entry, a group PR included" \
  'shared("fast-xml-parser"; "5.12.0").repos == ["one", "two"]
   and carriers("fast-xml-parser"; "5.12.0") == ["one#1 /", "one#2 /", "two#10 /app"]'
su_check "each PR keeps the gate's verdict on it alone" \
  '[shared("fast-xml-parser"; "5.12.0").prs[] | [.ready_to_merge, .blockers]]
   == [[true, []], [false, ["younger than the 3-day cooldown"]], [false, ["younger than the 3-day cooldown"]]]'
su_check "every field is the PR's own, as its repository lists it" \
  '[.shared_updates[].prs[] as $e | pr($e.repo; $e.number)
    | [.title, .url, .directory, .ready_to_merge, .blockers, .in_cooldown, .cooldown_ends, .semver]
      == ($e | [.title, .url, .directory, .ready_to_merge, .blockers, .in_cooldown, .cooldown_ends, .pr_semver])] | all'
su_check "a PR in its cooldown says when it ends, and one past it says nothing" \
  '[shared("fast-xml-parser"; "5.12.0").prs[] | .cooldown_ends] == [null, "2026-11-01T12:00:00Z", "2026-11-01T12:00:00Z"]'
su_check "each PR has its own starting version, and the PR's riskiest change is apart from the update's" \
  '[shared("vite"; "8.3.6").prs[] | [.from, .semver, .pr_semver]] == [["7.3.7", "major", "major"], ["8.3.5", "patch", "patch"]]
   and [shared("fast-xml-parser"; "5.12.0").prs[] | select(.number == 2) | [.semver, .pr_semver]] == [["minor", "major"]]'
su_check "another target version is another update" \
  '[.shared_updates[] | select(.package == "fast-xml-parser") | .to] == ["5.12.0"]'
su_check "the same update twice in one repository is not shared" 'all(.shared_updates[]; .package != "twice")'
su_check "an Updates line quoted in a PR whose title names its update shares nothing" \
  '(pr("one"; 4).updates | map(.package)) == ["left-pad"] and all(.shared_updates[]; .package != "left-pad")'
su_check "only Dependabot's PRs count" 'all(.shared_updates[]; .package != "right-pad")'
su_check "a repository that could not be collected is left out, and the entries come by package" \
  'repo("broken").error != null and [.shared_updates[].package] == ["fast-xml-parser", "vite"]'
check "one repository alone shares nothing" '.shared_updates == []' \
  "$(jq '.repos |= map(select(.name == "one"))' "$su_fixture" | KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq)"

echo
echo "daily summary"
check "a PR in cooldown says when it is free, and one that is not says nothing" \
  '(pr("alpha"; 2) | .in_cooldown and .cooldown_ends == "2026-11-01T12:00:00Z")
     and (pr("alpha"; 1) | (.in_cooldown | not) and .cooldown_ends == null)'
# The summary of a digest input, with the reports digest.jq renders from it.
summary_of() { jq -c --argjson reports "$(jq -c -f scripts/digest.jq <<<"$1")" -f scripts/summary.jq <<<"$1"; }
summary="$(summary_of "$(cat tests/fixtures/summary.json)")"
check "the summary takes the worst colour of the reports and says a merge changed something" \
  '.status == "red" and (.text | split("\n")[0]
     == "*Daily summary of 3 repositories, 2026-11-12: the merges below are all kogut changed.*")' "$summary"
check "kogut's PRs wait for the owner when green or past the follow-up limit" \
  '.text | contains("- alpha [#10](https://github.test/alpha/pull/10): kogut'"'"'s PR, green, for you to review and merge")
     and contains("- alpha [#11](https://github.test/alpha/pull/11): kogut'"'"'s PR, past its follow-up limit, so it is yours")' "$summary"
check "a ready PR waits for the owner, with a major and the auto-merge tier marked" \
  '.text | contains("- alpha [#1](https://github.test/alpha/pull/1): ready to merge, in the auto-merge tier")
     and contains("- alpha [#2](https://github.test/alpha/pull/2): ready to merge (major)\n")' "$summary"
check "an answered task and a feature plan wait for the owner, and kogut's own issue does not" \
  '.text | contains("[#20](https://github.test/alpha/issues/20): kogut answered the task, your turn")
     and contains("[#30](https://github.test/alpha/issues/30): a feature plan waits for your approval")
     and (contains("#21") or contains("#31") | not)' "$summary"
check "a refused token and an old secret are the owner's, and a fresh secret is not named" \
  '.text | contains("- alpha [release](https://github.test/alpha/actions/runs/100): a token was refused (release-token-rejected), and only you can replace it")
     and contains("- alpha [RELEASE_PAT](https://github.test/alpha/settings/secrets/actions): a secret 107 days old, so it may have expired")
     and (contains("NPM_TOKEN") | not)' "$summary"
check "red: the default branch with its cause, critical and high alerts, and red PRs, without Dependabot's own runs" \
  '.text | (split("**Red**\n")[1] | split("\n**")[0]) == ([
     "- alpha [release](https://github.test/alpha/actions/runs/100): red on main, 5 in a row: credentials (release-token-rejected)",
     "- alpha [CI](https://github.test/alpha/actions/runs/101): red on main, 2 in a row",
     "- alpha [1 critical, 2 high alerts](https://github.test/alpha/security/dependabot)",
     "- alpha [#5](https://github.test/alpha/pull/5): Dependabot'"'"'s PR, checks red",
     "- alpha [#12](https://github.test/alpha/pull/12): kogut'"'"'s PR, checks red"] | join("\n"))' "$summary"
check "the cooldown lists each PR with when it is free, earliest first, and what else holds it" \
  '.text | (split("**In cooldown**\n")[1] | split("\n**")[0]) == ([
     "- alpha [#4](https://github.test/alpha/pull/4): free from 2026-11-13 09:30 UTC; also checks are red",
     "- alpha [#3](https://github.test/alpha/pull/3): free from 2026-11-14 08:00 UTC"] | join("\n"))' "$summary"
check "auto-merge shows the latest record per PR, only for the repositories in the run" \
  '.text | contains("- alpha [#7](https://github.test/alpha/pull/7): merged\n")
     and contains("- alpha [#8](https://github.test/alpha/pull/8): not merged, over the limit of 1 merges a day")
     and (contains("is not ready") or contains("delta") | not)' "$summary"
check "a hold and a repository that could not be read are said" \
  '.text | contains("**On hold**\n- beta: since 2026-11-10: the owner works here")
     and contains("**Could not read**\n- gamma: could not be read")' "$summary"
check "no PR or issue title reaches the summary" '.text | contains("a title someone wrote") | not' "$summary"
check "a quiet run is green, changed nothing and says nothing waits" \
  '.status == "green" and .text == "*Daily summary of 1 repository: read-only, nothing was changed.*\nNothing waits for you, and nothing is red."' \
  "$(summary_of '{"repos": [{"name": "beta", "url": "https://github.test/beta", "dependabot_prs": [], "kogut_prs": [], "tasks": [],
    "other_prs": [], "ci_failing": [], "workflows_disabled": [], "hygiene_issues": []}]}')"

# notify.sh runs from a copy, with curl and gh faked, so nothing reaches Discord or GitHub.
notify_dir="$(mktemp -d)"
mkdir "$notify_dir/bin" "$notify_dir/outbox"
cp -R scripts kogut.config.json "$notify_dir/"
cat >"$notify_dir/bin/curl" <<'EOF'
#!/usr/bin/env bash
out="" data="" url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift ;;
    --data-binary) data="$2"; shift ;;
    -w | -H) shift ;;
    -*) ;;
    *) url="$1" ;;
  esac
  shift
done
echo "$url $data" >>"$CURL_LOG"
[ -z "$out" ] || echo '{"channel_id": "1"}' >"$out"
printf 200
EOF
printf '#!/bin/sh\nexit 1\n' >"$notify_dir/bin/gh"
chmod +x "$notify_dir/bin/curl" "$notify_dir/bin/gh"
: >"$notify_dir/curl.log"
# Built from parts, so this file holds nothing the secret scan takes for a webhook.
hook_base="https://discord.com/api/webhooks"
echo "DISCORD_WEBHOOK_FLAKEMETRY=$hook_base/1/repo" >"$notify_dir/.env"
notify_run() {
  local status=0 out
  out="$(CURL_LOG="$notify_dir/curl.log" KOGUT_OUTBOX="$notify_dir/outbox" PATH="$notify_dir/bin:$PATH" \
    "$notify_dir/scripts/notify.sh" "$@" 2>&1)" || status=$?
  jq -cn --argjson status "$status" --arg out "$out" --arg log "$(cat "$notify_dir/curl.log")" '{$status, $out, $log}'
}
echo "a summary" >"$notify_dir/outbox/summary.md"
check "without its webhook the summary is skipped with one line, and nothing is posted" \
  '. == {status: 0, out: "summary not sent: DISCORD_WEBHOOK_SUMMARY is not set in .env", log: ""}' \
  "$(notify_run --summary yellow)"
echo "a report" >"$notify_dir/outbox/flakemetry.md"
check "a repository's report goes to its own channel as before" \
  '.status == 0 and .out == "sent to Discord: flakemetry (1 message(s))"
     and (.log | capture("^(?<url>\\S+) (?<payload>.*)$") | (.url | endswith("/1/repo?wait=true"))
       and (.payload | fromjson | .embeds[0] | .title == "🟢 flakemetry" and .description == "a report\n"))' \
  "$(notify_run flakemetry green)"
: >"$notify_dir/curl.log"
echo "DISCORD_WEBHOOK_SUMMARY=$hook_base/2/summary" >>"$notify_dir/.env"
check "with its webhook the summary goes to its own channel, under its own title" \
  '.status == 0 and .out == "sent to Discord: summary (1 message(s))"
     and (.log | capture("^(?<url>\\S+) (?<payload>.*)$") | (.url | endswith("/2/summary?wait=true"))
       and (.payload | fromjson | .embeds[0] | .title == "🔴 All repositories" and .description == "a summary\n"))' \
  "$(notify_run --summary red)"
rm -rf "$notify_dir"

echo
echo "kogut's own repository"
# A snapshot of kogut's own repository: bash, jq and GitHub Actions, with no
# package.json, lockfile or Node pin, judged under the policy in kogut.config.json.
self_in="$(jq --slurpfile c kogut.config.json '.policy = $c[0].policy' tests/fixtures/self.json |
  KOGUT_NOW=2026-11-12T12:00:00Z jq -f scripts/signals.jq)"
check "kogut watches its own repository" 'any(.repos[]; .name == "ai-agentic-workflow")' "$(cat kogut.config.json)"
check "without package.json or a Node pin, the runtime watch flags nothing" \
  'repo("ai-agentic-workflow") | .runtime | .judged and (.flagged | not) and .pin == null and .line == null
     and .engines == null and (.conflict | not)' "$self_in"
check "without alerts or gaps it has no finding, so no issue" \
  'repo("ai-agentic-workflow") | .alerts.total == 0 and .alerts.uncovered == [] and .hygiene_issues == [] and .findings == []' "$self_in"
check "an update to its GitHub Actions can be ready, but never merges unattended" \
  'pr("ai-agentic-workflow"; 3) | .ready_to_merge and .semver == "patch" and (.auto_merge.eligible | not)
     and (.auto_merge.why | index("the title does not say deps-dev"))
     and (.auto_merge.why | index("the metadata names a dependency that is not direct:development"))' "$self_in"
check "its digest is green and says nothing about Node or alerts" \
  '.[0] | .status == "green" and (.text | contains("Nothing needs you.") and (contains("Node") | not) and (contains("Alerts") | not))' \
  "$(jq -c '.repos[0].dependabot_prs = []' <<<"$self_in" | jq -c -f scripts/digest.jq)"

# A fix never changes .claude/settings.json, nor the hooks, agents and workflows
# beside it, in kogut's own repository or any other.
stage_dir="$(mktemp -d)"
mkdir -p "$stage_dir/repo/.claude"
echo '{}' >"$stage_dir/repo/.claude/settings.json"
git -C "$stage_dir/repo" init -q
git -C "$stage_dir/repo" add -A
git -C "$stage_dir/repo" -c user.name=t -c user.email=t@example.com commit -q -m base
printf 'fix: a thing\n\nBody\n' >"$stage_dir/text.md"
staged() {
  bash -c 'set -euo pipefail; source scripts/lib.sh; kogut_scan() { cat >/dev/null; }; kogut_stage "$1" false "$2" "$3" && echo staged' \
    _ "$stage_dir/repo" "$stage_dir/text.md" "${1:-HEAD}" 2>&1 | jq -Rs .
}
unstage() { git -C "$stage_dir/repo" reset -q --hard && git -C "$stage_dir/repo" clean -fdq; }
echo '{"permissions": {"allow": ["Bash(*)"]}}' >"$stage_dir/repo/.claude/settings.json"
check "a fix that changes .claude/settings.json is refused" \
  'contains("the fix changes .claude/settings.json: what an agent may run is the owner'"'"'s to set, by hand")' "$(staged)"
unstage
rm "$stage_dir/repo/.claude/settings.json"
check "so is one that deletes it" 'contains("the fix changes .claude/settings.json")' "$(staged)"
unstage
mkdir -p "$stage_dir/repo/app/.claude"
echo '{}' >"$stage_dir/repo/app/.claude/settings.json"
check "and one in a subdirectory" 'contains("the fix changes app/.claude/settings.json")' "$(staged)"
unstage
mkdir -p "$stage_dir/repo/.claude/agents"
echo x >"$stage_dir/repo/.claude/agents/kogut-fixer.md"
check "so is one that adds an agent, which names its own tools" \
  'contains("the fix changes .claude/agents/kogut-fixer.md: what an agent may run is the owner'"'"'s to set, by hand")' "$(staged)"
unstage
mkdir -p "$stage_dir/repo/app/.claude/workflows"
echo x >"$stage_dir/repo/app/.claude/workflows/kogut-agents.js"
check "and one that adds a workflow, which says which agents start" \
  'contains("the fix changes app/.claude/workflows/kogut-agents.js")' "$(staged)"
unstage
# git quotes a name outside ASCII unless it is asked not to, and the rules above
# then miss it.
mkdir -p "$stage_dir/repo/.claude/agents"
echo x >"$stage_dir/repo/.claude/agents/$accented.md"
check "an agent whose name git would quote is refused like any other" \
  'contains("the fix changes .claude/agents/'"$accented"'.md")' "$(staged)"
unstage
mkdir -p "$stage_dir/repo/.github/workflows"
echo x >"$stage_dir/repo/.github/workflows/$accented.yml"
check "so is a workflow file without --workflows" \
  'contains("the fix changes .github/workflows/: pass --workflows")' "$(staged)"
unstage
echo x >"$stage_dir/repo/$accented.orig"
check "and a leftover copy" 'contains("the fix adds '"$accented"'.orig")' "$(staged)"
unstage
mkdir -p "$stage_dir/repo/other/.Claude"
echo '{}' >"$stage_dir/repo/other/.Claude/Settings.json"
check "settings in another case are the same file on macOS, and are refused" \
  'contains("the fix changes other/.Claude/Settings.json")' "$(staged)"
unstage
mkdir -p "$stage_dir/repo/.claude/hooks"
echo x >"$stage_dir/repo/.claude/hooks/guard.sh"
check "a fix that changes a hook, which checks every call, is refused" \
  'contains("the fix changes .claude/hooks/guard.sh: what an agent may run is the owner'"'"'s to set, by hand")' "$(staged)"
unstage
# git lists a link as one path, with nothing after it, so the files behind it
# show under their own names, which no rule looks at.
mkdir -p "$stage_dir/repo/tools/agent" "$stage_dir/repo/web"
echo '{}' >"$stage_dir/repo/tools/agent/settings.json"
ln -s ../tools/agent "$stage_dir/repo/web/.claude"
check "a link in the place of .claude is refused, whatever it leads to" 'contains("the fix changes web/.claude: ")' "$(staged)"
unstage
for owned_dir in hooks agents workflows; do
  mkdir -p "$stage_dir/repo/tools/agent"
  echo x >"$stage_dir/repo/tools/agent/a.md"
  ln -s ../tools/agent "$stage_dir/repo/.claude/$owned_dir"
  check "so is one in the place of .claude/$owned_dir" 'contains("the fix changes .claude/'"$owned_dir"': ")' "$(staged)"
  unstage
done
# U+212A and U+017F, which macOS takes for a k and an s.
kelvin=$'\342\204\252' long_s=$'\305\277'
for owned_path in "hoo${kelvin}s/guard.sh" "wor${kelvin}flows/a.js" "agent$long_s/a.md" "${long_s}ettings.json"; do
  mkdir -p "$(dirname "$stage_dir/repo/app/.claude/$owned_path")"
  echo x >"$stage_dir/repo/app/.claude/$owned_path"
  check "a name macOS opens as the same file is refused: $owned_path" \
    'contains("the fix changes app/.claude/'"$owned_path"': ")' "$(staged)"
  unstage
done
mkdir -p "$stage_dir/repo/docs/claude/hooks" "$stage_dir/repo/.claude/skills/kogut/hooks"
echo x >"$stage_dir/repo/docs/claude/hooks/a.md"
echo x >"$stage_dir/repo/docs/my.claude"
echo x >"$stage_dir/repo/.claude/skills/kogut/hooks/$accented.md"
echo x >"$stage_dir/repo/.claudeignore"
check "a name that only looks like one of these goes through" '. == "staged\n"' "$(staged)"
unstage
mkdir -p "$stage_dir/repo/.claude/skills/kogut" "$stage_dir/repo/scripts"
echo x >"$stage_dir/repo/.claude/skills/kogut/SKILL.md"
echo x >"$stage_dir/repo/scripts/signals.jq"
check "kogut's scripts and its skill go to the owner's review like any fix" '. == "staged\n"' "$(staged)"
unstage

# But not what a skill says about its tools and hooks: allowed-tools lets a tool
# run without asking, and hooks run commands of their own.
skill="$stage_dir/repo/.claude/skills/ship/SKILL.md"
mkdir -p "${skill%/*}"
cat >"$skill" <<'EOF'
---
name: ship
description: |
  Ships it.
  hooks: a word in the description
allowed-tools: Read
hooks:
  PreToolUse:
    - matcher: Bash
---

# Ship
EOF
commit_stage() { git -C "$stage_dir/repo" add -A && git -C "$stage_dir/repo" -c user.name=t -c user.email=t@example.com commit -q -m "$1"; }
edit_skill() { sed "$1" "$skill" >"$stage_dir/edited" && cp "$stage_dir/edited" "$skill"; }
commit_stage skill
edit_skill 's/Ships it/Ships the release/; s/a word/one word/; s/^name: ship/name: shipper/'
printf 'allowed-tools: Bash(*)\nhooks: {}\n' >>"$skill"
check "a fix may change a skill's description and its text, whatever words they use" '. == "staged\n"' "$(staged)"
unstage
edit_skill 's/^allowed-tools: .*/allowed-tools: Bash(*)/'
check "a fix that changes a skill's allowed-tools is refused" \
  'contains("the fix changes the allowed-tools or hooks of .claude/skills/ship/SKILL.md: what an agent may run is the owner'"'"'s to set, by hand")' "$(staged)"
unstage
edit_skill 's/matcher: Bash/matcher: Read/'
check "so is one that changes a hook of a skill" 'contains("the fix changes the allowed-tools or hooks of .claude/skills/ship/SKILL.md: ")' "$(staged)"
unstage
edit_skill '/^hooks:/,/matcher/d'
check "or takes its hooks out" 'contains("the fix changes the allowed-tools or hooks of .claude/skills/ship/SKILL.md: ")' "$(staged)"
unstage
rm "$skill"
check "or deletes a skill that has them" 'contains("the fix changes the allowed-tools or hooks of .claude/skills/ship/SKILL.md: ")' "$(staged)"
unstage
# A refresh is measured from the base it merged in, and the base's own change to
# a skill is not the fix's.
edit_skill 's/^allowed-tools: .*/allowed-tools: Grep/'
commit_stage base-moved
moved="$(git -C "$stage_dir/repo" rev-parse HEAD)"
git -C "$stage_dir/repo" reset -q --soft HEAD~1
echo x >"$stage_dir/repo/fix.txt"
check "what the PR's base changed in a skill is not the fix's to answer for" '. == "staged\n"' "$(staged "$moved")"
check "and without that base it is refused" 'contains("the fix changes the allowed-tools or hooks of ")' "$(staged)"
unstage
# Each way to spell the keys, and each place Claude Code reads them from.
spelled() {
  mkdir -p "$(dirname "$stage_dir/repo/$2")"
  printf '%b' "$3" >"$stage_dir/repo/$2"
  check "$1" 'contains("the fix changes the allowed-tools or hooks of '"$2"': ")' "$(staged)"
  unstage
}
new=.claude/skills/new/SKILL.md
spelled "a new skill with allowed-tools is refused" "$new" '---\nname: new\nallowed-tools: Bash(*)\n---\n'
spelled "so is one with hooks" "$new" '---\nname: new\nhooks:\n  Stop: []\n---\n'
spelled "one that says which tools it goes without" "$new" '---\ndisallowed-tools: Edit\n---\n'
spelled "a list under the key" "$new" '---\nallowed-tools:\n- Bash(*)\n---\n'
spelled "a space before the colon" "$new" '---\nhooks : {}\n---\n'
spelled "a quoted key" "$new" '---\nname: new\n"hooks": {}\n---\n'
spelled "an escaped key" "$new" '---\n"allowed\\x2dtools": Bash(*)\n---\n'
spelled "an explicit key" "$new" '---\n? hooks\n: {}\n---\n'
spelled "a flow mapping" "$new" '---\n{name: new, hooks: {}}\n---\n'
spelled "an indented frontmatter" "$new" '---\n  name: new\n  hooks: {}\n---\n'
spelled "Windows line ends" "$new" '---\r\nname: new\r\nhooks: {}\r\n---\r\n'
spelled "a lone carriage return for a line end" "$new" '---\nname: new\rhooks: {}\n---\n'
spelled "a byte order mark and an empty line before it" "$new" '\0357\0273\0277\n---\nhooks: {}\n---\n'
spelled "a skill in a subdirectory, in another case" "app/.Claude/Skills/new/skill.md" '---\nhooks: {}\n---\n'
spelled "a command, which takes the same keys" ".claude/commands/web/deploy.md" '---\nallowed-tools: Bash(*)\n---\n'
spelled "a SKILL.md of a plugin, outside .claude" "plugin/skills/new/SKILL.md" '---\nallowed-tools: Bash(*)\n---\n'
mkdir -p "$stage_dir/repo/${new%/*}" "$stage_dir/repo/docs"
printf -- '---\n# A comment\nname: new\ndescription: New\npaths:\n- src/**\n---\nhooks: none\n' >"$stage_dir/repo/$new"
printf -- '---\nhooks: the page about hooks\n---\n' >"$stage_dir/repo/docs/hooks.md"
awk 'BEGIN { for (i = 0; i < 20000; i++) print "hooks: a long file" }' >"$stage_dir/repo/.claude/skills/new/long.md"
check "a new skill without them goes through, and so does a page of the docs" '. == "staged\n"' "$(staged)"
unstage
# The files behind a link go by names no rule looks at.
for linked in .claude/skills/new .claude/skills/new/SKILL.md .claude/commands; do
  mkdir -p "$(dirname "$stage_dir/repo/$linked")" "$stage_dir/repo/tools"
  echo x >"$stage_dir/repo/tools/a.md"
  ln -s "$stage_dir/repo/tools" "$stage_dir/repo/$linked"
  check "a link in the place of $linked is refused" \
    'contains("the fix changes '"$linked"', a link that puts other files in the place of a skill: ")' "$(staged)"
  unstage
done
# Claude Code loads such a skill as a plugin, with the hooks in it.
mkdir -p "$stage_dir/repo/.claude/skills/new/.claude-plugin"
echo '{}' >"$stage_dir/repo/.claude/skills/new/.claude-plugin/plugin.json"
check "a fix that makes a skill a plugin is refused" \
  'contains("the fix changes .claude/skills/new/.claude-plugin/plugin.json, in a skill that is a plugin")' "$(staged)"
commit_stage plugin
mkdir "$stage_dir/repo/.claude/skills/new/hooks"
echo '{}' >"$stage_dir/repo/.claude/skills/new/hooks/hooks.json"
check "so is one that changes the hooks of a skill that is one" \
  'contains("the fix changes .claude/skills/new/hooks/hooks.json, in a skill that is a plugin")' "$(staged)"
unstage
# A side of the change that cannot be read is no answer.
blob="$(git -C "$stage_dir/repo" rev-parse "HEAD:.claude/skills/ship/SKILL.md")"
echo more >>"$skill"
mv "$stage_dir/repo/.git/objects/${blob:0:2}/${blob:2}" "$stage_dir/blob"
check "a skill that cannot be read holds the fix" 'contains("could not read the skills the fix changes")' "$(staged)"
mv "$stage_dir/blob" "$stage_dir/repo/.git/objects/${blob:0:2}/${blob:2}"
unstage
mkdir -p "$stage_dir/repo/docs"
echo x >"$stage_dir/repo/docs/cli.md"
echo y >"$stage_dir/repo/docs/cli.md.orig"
check "a fix that adds a merge tool's leftover copy is refused" \
  'contains("the fix adds docs/cli.md.orig, a copy a merge, a patch or an editor left behind")' "$(staged)"
unstage
echo x >"$stage_dir/repo/a.rej"
echo x >"$stage_dir/repo/b.bak"
check "so is a patch's reject or a backup" 'contains("the fix adds a.rej")' "$(staged)"
unstage
echo x >"$stage_dir/repo/old.orig"
git -C "$stage_dir/repo" add -A
git -C "$stage_dir/repo" -c user.name=t -c user.email=t@example.com commit -q -m leftover
rm "$stage_dir/repo/old.orig"
check "but a fix that deletes one goes through" '. == "staged\n"' "$(staged)"
rm -rf "$stage_dir"

# Until the owner installs the App on it and gives it a channel, the scripts that
# run over every repository skip it and say why, and the others go on. A copy of
# the scripts runs with the collection, gh, curl and the merge faked; the App is
# installed everywhere else, and REFUSE names a repository whose token GitHub refuses.
self_dir="$(mktemp -d)"
mkdir "$self_dir/bin"
cp -R scripts kogut.config.json "$self_dir/"
cat >>"$self_dir/scripts/lib.sh" <<'EOF'
kogut_app_jwt() { echo test-jwt; }
kogut_app_token() {
  [ "$1" != ai-agentic-workflow ] || die "the kogut App is not installed on $1"
  [ "$1" != "${REFUSE:-}" ] || die "GitHub refused an installation token for $1"
  echo test-token
}
kogut_app_read_token() {
  local r
  for r in "$@"; do [ "$r" != ai-agentic-workflow ] || die "the kogut App is not installed on $r"; done
  echo test-read-token
}
EOF
cat >"$self_dir/scripts/collect.sh" <<'EOF'
#!/usr/bin/env bash
# Every repository has one patch the auto-merge tier takes, and one finding.
root="$(cd "$(dirname "$0")/.." && pwd)"
[ $# -gt 0 ] || set -- $(jq -r '.repos[].name' "$root/kogut.config.json")
jq -cn '{repos: [$ARGS.positional[] | {name: ., url: "https://github.test/\(.)", error: null,
  ci_failing: [], kogut_prs: [], tasks: [], other_prs: [], workflows_disabled: [], hygiene_issues: [],
  dependabot_prs: [{number: 1, title: "chore(deps-dev): bump x from 1.0.0 to 1.0.1", url: "https://github.test/\(.)/pull/1",
    head: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", ready_to_merge: true, blockers: [], semver: "patch",
    mergeable: "MERGEABLE", auto_merge: {eligible: true, why: []}}],
  findings: [{key: "hygiene", kind: "hygiene", auto: true, title: "Repository hygiene gaps", slug: "hygiene",
    facts: {issues: ["merged branches are not deleted"]}}]}]}' --args "$@"
EOF
cat >"$self_dir/scripts/merge-dependabot.sh" <<'EOF'
#!/usr/bin/env bash
echo "merged $1 #$2"
EOF
cat >"$self_dir/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$GH_LOG"
case "$*" in
  *"issues?state=open"*) echo '[]' ;;
  "api repos/"*"/labels/"*) exit 1 ;;
  "api -X POST repos/"*"/issues --input -"*) cat >/dev/null; echo '#1 https://github.test/1' ;;
  "api users/"*) echo 1 ;;
esac
EOF
# Answers like GitHub: the App's installation is missing on kogut's own repository
# only, and Discord takes every post.
cat >"$self_dir/bin/curl" <<'EOF'
#!/usr/bin/env bash
out="" write=false fail=false url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift ;;
    -w) write=true; shift ;;
    -H | --data | --data-binary | -X) shift ;;
    -f*) fail=true ;;
    -*) ;;
    *) url="$1" ;;
  esac
  shift
done
echo "$url" >>"$CURL_LOG"
code=200 body='{"id": 1, "channel_id": "1", "permissions": {"metadata": "read"}}'
case "$url" in */repos/*/ai-agentic-workflow/installation) code=404 body='{"message": "Not Found"}' ;; esac
if [ -n "$out" ]; then printf '%s' "$body" >"$out"; elif [ "$write" = false ]; then printf '%s' "$body"; fi
[ "$write" = false ] || printf '%s' "$code"
[ "$fail" = false ] || [ "$code" = 200 ] || exit 22
EOF
chmod +x "$self_dir/bin/gh" "$self_dir/bin/curl" "$self_dir/scripts/collect.sh" "$self_dir/scripts/merge-dependabot.sh"
# Every repository but kogut's own has a webhook, written in two parts so no
# whole webhook URL sits in this file.
hook="https://discord.com/api/webhooks"
n=0
for r in $(jq -r '.repos[].name' kogut.config.json); do
  key="DISCORD_WEBHOOK_$(tr '[:lower:]-' '[:upper:]_' <<<"$r")"
  if [ "$r" = ai-agentic-workflow ]; then echo "$key="; else n=$((n + 1)) && echo "$key=$hook/$n/test"; fi
done >"$self_dir/.env"
others="$(jq '[.repos[] | select(.name != "ai-agentic-workflow")] | length' kogut.config.json)"
self_run() { # status, output and both logs of one call in the copy, as JSON
  local status=0 out
  : >"$self_dir/gh.log"
  : >"$self_dir/curl.log"
  out="$(GH_LOG="$self_dir/gh.log" CURL_LOG="$self_dir/curl.log" KOGUT_HOLD_FILE=/nonexistent PATH="$self_dir/bin:$PATH" \
    "$@" 2>&1)" || status=$?
  jq -cn --argjson status "$status" --arg out "$out" --rawfile gh "$self_dir/gh.log" --rawfile curl "$self_dir/curl.log" \
    '{$status, $out, $gh, $curl}'
}

daily="$(self_run "$self_dir/scripts/daily.sh")"
check "the daily job finishes, and skips it twice, saying why" \
  '.status == 0 and (.out | contains("ai-agentic-workflow: skipped, the kogut App is not installed on ai-agentic-workflow")
     and contains("ai-agentic-workflow: not posted, it has no Discord webhook in .env yet"))' "$daily"
check "the other repositories still get their merge and their digest" \
  '([.out | scan("merged [a-z0-9-]+ #1")] | length) == '"$others"' and (.out | contains("merged ai-agentic-workflow") | not)
   and ([.curl | scan("webhooks/[0-9]+/test[?]wait=true")] | length) == '"$others"'
   and ([.out | scan("sent to Discord: [a-z0-9-]+")] | length) == '"$others" "$daily"
daily_at() { # the local time, then daily.sh's arguments; adds the day it records as ran_on
  local at="$1" out
  shift
  out="$(KOGUT_LOCAL_NOW="$at" self_run "$self_dir/scripts/daily.sh" "$@")"
  jq -c --arg d "$(cat "$self_dir/.kogut/daily-last-run" 2>/dev/null)" '. + {ran_on: $d}' <<<"$out"
}
quiet='.status == 0 and .out == "" and .gh == "" and .curl == ""'
rm -f "$self_dir/.kogut/daily-last-run"
check "a start before the time does nothing, and says nothing" \
  "$quiet and .ran_on == \"\"" "$(daily_at "2030-01-02 08:59" --catch-up 09:00)"
check "the first start at or after the time runs the job, and records the day" \
  '.status == 0 and (.out | startswith("--- daily run, 2030-01-02 09:35") and contains("sent to Discord")) and .ran_on == "2030-01-02"' \
  "$(daily_at "2030-01-02 09:35" --catch-up 09:00)"
check "a later start on the same day does nothing" \
  "$quiet and .ran_on == \"2030-01-02\"" "$(daily_at "2030-01-02 23:59" --catch-up 09:00)"
check "the next day's first start after the time runs it again" \
  '.status == 0 and (.out | contains("sent to Discord")) and .ran_on == "2030-01-03"' \
  "$(daily_at "2030-01-03 09:00" --catch-up 09:00)"
touch "$self_dir/.kogut/daily-run-now"
check "a run the owner asked for goes ahead whatever the time and the day's run say" \
  '.status == 0 and (.out | contains("sent to Discord"))' "$(daily_at "2030-01-03 07:00" --catch-up 09:00)"
check "and only once" \
  "$quiet" "$(daily_at "2030-01-03 07:01" --catch-up 09:00)"
check "a time that is not HH:MM fails before anything runs" \
  '.status == 1 and (.out | contains("the time must be HH:MM: 9am")) and .gh == ""' \
  "$(daily_at "2030-01-03 10:00" --catch-up 9am)"
check "the digest renders it without posting, and a dry run leaves .env alone" \
  '.status == 0 and (.out | contains("--- ai-agentic-workflow (yellow)")) and (.curl | contains("webhooks") | not)' \
  "$(self_run "$self_dir/scripts/digest.sh" --dry-run)"
check "notify.sh --check shows it without a channel, and passes" \
  '.status == 0 and (.out | contains("none  ai-agentic-workflow → no channel yet: DISCORD_WEBHOOK_AI_AGENTIC_WORKFLOW is not set in .env"))
   and ([.out | scan("(?m)^ok    ")] | length) == '"$others" "$(self_run "$self_dir/scripts/notify.sh" --check)"

check "app.sh check shows it as not installed, with the link, and passes" \
  '.status == 0 and (.out | contains("none  ai-agentic-workflow → kogut-agent is not installed there yet")
     and contains("to install it on ai-agentic-workflow: https://github.com/apps/kogut-agent/installations/new")
     and contains("granted: metadata: read") and (contains("FAIL") | not)
     and contains("ok    a read token for every repository kogut-agent is installed on"))
   and ([.out | scan("(?m)^ok    [a-z0-9-]+$")] | length) == '"$others" "$(self_run "$self_dir/scripts/app.sh" check)"
check "app.sh check still fails a token refused where the App is installed" \
  '.status == 1 and (.out | contains("FAIL  flakemetry"))' "$(REFUSE=flakemetry self_run "$self_dir/scripts/app.sh" check)"

issues="$(self_run "$self_dir/scripts/issues.sh" ai-agentic-workflow flakemetry)"
check "issues.sh skips it, saying why, and goes on to the next" \
  '.status == 0 and (.out | contains("ai-agentic-workflow: skipped, the kogut App is not installed on ai-agentic-workflow")
     and contains("flakemetry: opened #1")) and (.gh | contains("ai-agentic-workflow") | not)' "$issues"
check "issues.sh still stops on a token refused for another reason" \
  '.status == 1 and (.out | contains("GitHub refused an installation token for flakemetry")) and (.out | contains("flakemetry: skipped") | not)' \
  "$(REFUSE=flakemetry self_run "$self_dir/scripts/issues.sh" flakemetry)"

# digest-schedule.sh run, with a launchctl that knows the job only when LC_JOB
# is set. Neither the copy's own state nor launchd is touched when it does not.
cat >"$self_dir/bin/launchctl" <<'EOF'
#!/usr/bin/env bash
echo "launchctl $*" >>"$GH_LOG"
[ -n "${LC_JOB:-}" ] || { echo "Could not find service" >&2; exit 113; }
EOF
chmod +x "$self_dir/bin/launchctl"
rm -f "$self_dir/.kogut/daily-run-now"
schedule_run() { # digest-schedule.sh run, and whether it left a run for the next start
  local out
  out="$(self_run "$self_dir/scripts/digest-schedule.sh" run)"
  jq -c --arg asked "$([ -e "$self_dir/.kogut/daily-run-now" ] && echo there || echo none)" '. + {$asked}' <<<"$out"
}
check "a run by launchd of a job that is not installed names the script to run instead" \
  '.status == 1 and (.out | contains("the daily job is not installed") and contains("./scripts/daily.sh"))
   and (.gh | contains("kickstart") | not) and .asked == "none"' "$(schedule_run)"
check "an installed job is started" \
  '.status == 0 and (.gh | contains("launchctl kickstart ")) and .asked == "there"' "$(LC_JOB=1 schedule_run)"
rm -f "$self_dir/.kogut/daily-run-now"

# The collection fails as a whole, at once or, with SECOND set, on the read again
# that a PR of unknown mergeability asks for. No wait is real.
cat >"$self_dir/scripts/collect.sh" <<'EOF'
#!/usr/bin/env bash
if [ -n "${SECOND:-}" ] && [ ! -e "$SECOND" ]; then
  touch "$SECOND"
  echo '{"repos": [{"name": "flakemetry", "error": null, "dependabot_prs": [{"number": 1, "mergeable": "UNKNOWN"}]}]}'
  exit 0
fi
echo "kogut: the collection broke" >&2
exit 5
EOF
printf '#!/usr/bin/env bash\n' >"$self_dir/bin/sleep"
chmod +x "$self_dir/bin/sleep"
check "a collection that fails fails the merges, and does not pass for a day with nothing to merge" \
  '.status == 1 and (.out | contains("the collection broke") and contains("the collection failed, so nothing merged"))' \
  "$(self_run "$self_dir/scripts/auto-merge.sh")"
check "so does one that fails on the second read" \
  '.status == 1 and (.out | contains("the collection failed, so nothing merged"))' \
  "$(SECOND="$self_dir/second" self_run "$self_dir/scripts/auto-merge.sh")"
check "and it fails the digest, which posts nothing" \
  '.status == 1 and (.out | contains("the collection failed; no digest was posted")) and .curl == ""' \
  "$(self_run "$self_dir/scripts/digest.sh")"
check "and the daily job, which says both" \
  '.status == 1 and (.out | contains("so nothing merged") and contains("no digest was posted"))' \
  "$(self_run "$self_dir/scripts/daily.sh")"
rm -rf "$self_dir"

echo
echo "the cooldown on what kogut's PRs lock"
lc_fixture=tests/fixtures/lockfile-cooldown.json
lc="$(KOGUT_NOW=2026-11-12T12:00:00Z jq -f scripts/signals.jq "$lc_fixture")"
lc_helpers='def k($n): .repos[] | select(.name == "locks") | .kogut_prs[] | select(.number == $n);'
lc_check() { check "$1" "$lc_helpers $2" "${3:-$lc}"; }
lc_check "a green PR that locks a release younger than the cooldown is not the owner's to review yet" \
  'k(40) | .needs == "cooldown" and .cooldown.held and .cooldown.until == "2026-11-14T07:59:15Z"'
lc_check "it names each young release, youngest first, with the day it clears" \
  'k(40).cooldown.young | map("\(.name)@\(.version) \(.until)")
     == ["rolldown@1.2.19 2026-11-14T07:59:15Z", "@rolldown/binding-darwin-arm64@1.2.19 2026-11-14T07:44:22Z",
         "vite@8.3.8 2026-11-14T02:49:46Z"]'
lc_check "a release that came of age after the collection holds nothing" \
  'k(42) | .needs == "review" and (.cooldown | .held == false and .young == [] and .youngest.name == "lightningcss")'
lc_check "a PR that changes no lockfile is unaffected" \
  'k(41) | .needs == "review" and .cooldown == {lockfiles: [], count: 0, youngest: null, young: [], until: null, unread: [], held: false}'
lc_check "a lockfile kogut does not read holds the PR, with no end date" \
  'k(43) | .needs == "cooldown" and .cooldown.until == null and .cooldown.unread == ["yarn.lock is a lockfile kogut does not read"]'
lc_check "so does a date that cannot be read" \
  'k(47) | .needs == "cooldown" and .cooldown.unread == ["odd@1.0.0 has no publish date kogut can read"]'
lc_check "red checks and the owner's feedback still come first, and a pending PR waits" \
  '[k(44, 48, 46) | .needs] == ["fix-ci", "answer", "wait"] and all(k(44, 48, 46); .cooldown.held)'
lc_check "a snapshot from before lockfiles were read judges nothing" 'k(45) | .cooldown == null and .needs == "review"'
lc_check "on the clock past the youngest release, the PR is the owner's again" \
  'k(40) | .needs == "review" and .cooldown.young == [] and .cooldown.until == null' \
  "$(KOGUT_NOW=2026-11-14T08:00:00Z jq -f scripts/signals.jq "$lc_fixture")"
lc_check "without cooldown_days a PR that locks new releases is held, and one that locks none is not" \
  '(k(42) | .needs == "cooldown" and .cooldown.unread == ["the policy names no cooldown_days"]) and (k(41).needs == "review")' \
  "$(jq '.policy |= del(.cooldown_days)' "$lc_fixture" | KOGUT_NOW=2026-11-12T12:00:00Z jq -f scripts/signals.jq)"
lc_check "the digest says until when, apart from what waits for the owner" \
  '.[0].text | contains("**kogut PRs in cooldown:** [#40](https://github.com/example/locks/pull/40) until 2026-11-14,")
     and contains("[#43](https://github.com/example/locks/pull/43) (not every release it locks could be dated)")
     and (capture("waiting for you:\\*\\* (?<l>[^\n]*)").l | contains("#41") and contains("#42") and (contains("#40") | not))' \
  "$(jq -c -f scripts/digest.jq <<<"$lc")"
lc_check "the summary lists them with what the cooldown holds, not with what waits for the owner" \
  '.text | (split("**In cooldown**\n")[1] | split("\n**")[0] | split("\n")
       | index("- locks [#40](https://github.com/example/locks/pull/40): kogut'"'"'s PR, free from 2026-11-14 07:59 UTC") != null
         and index("- locks [#43](https://github.com/example/locks/pull/43): kogut'"'"'s PR, held until every release it locks can be dated") != null)
     and (split("**Waits for you**\n")[1] | split("\n**")[0] | contains("#41") and (contains("#40") or contains("#43") | not))' \
  "$(summary_of "$lc")"
check "a kogut PR in its cooldown leaves the digest green" \
  '.[0] | .status == "green" and (.text | contains("**kogut PRs in cooldown:** [#9](https://example/r/pull/9) until 2026-11-14") and contains("Nothing needs you."))' \
  "$(digest_full '{repos: [quiet + {kogut_prs: [{number: 9, url: "https://example/r/pull/9", needs: "cooldown", cooldown: {until: "2026-11-14T07:59:15Z", unread: []}}]}]}')"
# A red kogut PR whose commits, reviews and comments could not be read.
unread_pr='{number: 9, url: "https://example/r/pull/9", checks: "red", needs: "unread", timeline_unread: true, attempts: null, feedback: null}'
check "a kogut PR that could not be read is said in the digest, and is neither kogut's work nor the owner's" \
  '.[0] | .status == "green" and (.text | contains("**kogut PRs not read:** [#9](https://example/r/pull/9)")
     and contains("Nothing needs you.") and (contains("waiting for you") or contains("work for kogut") | not))' \
  "$(digest_full '{repos: [quiet + {kogut_prs: ['"$unread_pr"']}]}')"
check "the summary lists it with what could not be read, never with what waits for the owner" \
  '.text | (split("**Could not read**\n")[1] | split("\n**")[0]
       == "- r [#9](https://example/r/pull/9): kogut'"'"'s PR, its commits, reviews and comments could not be read")
     and contains("Nothing waits for you.") and (contains("**Waits for you**") | not)
     and contains("- r [#9](https://example/r/pull/9): kogut'"'"'s PR, checks red")' \
  "$(summary_of "$(jq -cn 'def quiet: {name: "r", url: "https://example/r", ci_failing: [], dependabot_prs: [], kogut_prs: [],
      tasks: [], other_prs: [], workflows_disabled: [], hygiene_issues: []}; {repos: [quiet + {kogut_prs: ['"$unread_pr"']}]}')")"

locks=tests/fixtures/lockfiles
lines() { jq -R -s -c 'split("\n") | map(select(. != ""))'; }
check "a pnpm lockfile yields the releases only the new one locks, and not its local packages" \
  '. == ["@rolldown/binding-darwin-arm64@1.2.19", "from-git@https://codeload.github.com/example/from-git/tar.gz/abc123",
         "rolldown@1.2.19", "vite@8.3.8"]' \
  "$(./scripts/releases.sh new "$locks/before/pnpm-lock.yaml" "$locks/after/pnpm-lock.yaml" | lines)"
check "an npm lockfile goes by the real name of an alias, and skips links, workspaces and file: packages" \
  '. == ["@scope/pkg@2.0.0", "gitdep@git+ssh://git@github.com/example/gitdep.git#abc123", "qs@6.14.0", "string-width@4.2.3"]' \
  "$(./scripts/releases.sh new "$locks/before/package-lock.json" "$locks/after/package-lock.json" | lines)"
check "a lockfile the base does not have makes everything new, and version 6 keys lose their peers" \
  '. == ["@scope/x@1.0.0", "vite@5.0.0"]' \
  "$(./scripts/releases.sh new "$locks/nowhere/pnpm-lock.yaml" "$locks/v6/pnpm-lock.yaml" | lines)"
lock_dir="$(mktemp -d)"
mkdir "$lock_dir/v5" "$lock_dir/v1"
printf 'lockfileVersion: 5.4\n\npackages:\n\n  /vite/2.0.0:\n    dev: true\n' >"$lock_dir/v5/pnpm-lock.yaml"
printf '{"lockfileVersion": 1, "dependencies": {"qs": {"version": "6.14.0"}}}\n' >"$lock_dir/v1/package-lock.json"
printf 'qs@6.14.0:\n  version "6.14.0"\n' >"$lock_dir/yarn.lock"
for f in v5/pnpm-lock.yaml v1/package-lock.json yarn.lock; do
  check "a format kogut does not read fails: $f" '.status != 0 and .out != ""' \
    "$(status=0; out="$(./scripts/releases.sh new "$lock_dir/none" "$lock_dir/$f" 2>&1)" || status=$?
      jq -cn --argjson status "$status" --arg out "$out" '{$status, $out}')"
done
rm -rf "$lock_dir"

# npm's answers come from the fixture, so nothing here reaches the registry.
npm_cache="$(mktemp -d)"
jq -r 'keys[]' "$locks/npm.json" | while IFS= read -r name; do
  jq -c --arg n "$name" '.[$n]' "$locks/npm.json" >"$npm_cache/${name/\//%2F}.json"
done
dated() { KOGUT_NOW=2026-11-12T12:00:00Z KOGUT_NPM_CACHE="$npm_cache" ./scripts/releases.sh published "$@"; }
check "npm dates each release, and those inside the cooldown are listed youngest first" \
  '.count == 4 and .youngest == {name: "rolldown", version: "1.2.19", published_at: "2026-11-11T07:59:15Z"}
     and (.recent | map(.name)) == ["rolldown", "@rolldown/binding-darwin-arm64", "vite"]
     and .unread == ["from-git@https://codeload.github.com/example/from-git/tar.gz/abc123 is not a release on the npm registry"]' \
  "$(./scripts/releases.sh new "$locks/before/pnpm-lock.yaml" "$locks/after/pnpm-lock.yaml" | dated 3)"
check "an old release is not recent, and a package npm does not have is unread" \
  '.youngest.name == "qs" and .recent == []
     and .unread == ["@scope/pkg is not on the npm registry", "gitdep@git+ssh://git@github.com/example/gitdep.git#abc123 is not a release on the npm registry"]' \
  "$(./scripts/releases.sh new "$locks/before/package-lock.json" "$locks/after/package-lock.json" | dated 3)"
check "a release npm took down, an error, a missing version or date and a name kogut does not ask for are unread" \
  '.youngest == null and .recent == [] and .unread == [
     "Bad Name@1.0.0 is not a release on the npm registry",
     "the npm registry did not answer for flaky (HTTP 503)",
     "pulled@1.0.1 was taken down from the npm registry",
     "the npm registry gives no publish time for undated@1.0.0",
     "the npm registry has no vite@9.9.9"]' \
  "$(printf 'pulled@1.0.1\nflaky@2.0.0\nvite@9.9.9\nundated@1.0.0\nBad Name@1.0.0\n' | dated 3)"
check "more packages than kogut looks up leaves them all unread" \
  '.youngest == null and .recent == [] and .unread == ["2 new releases from 2 packages, and kogut looks up at most 1"]' \
  "$(printf 'vite@8.3.8\nrolldown@1.2.19\n' | KOGUT_RELEASE_LOOKUPS=1 dated 3)"
check "nothing new is nothing to wait for" '. == {count: 0, youngest: null, recent: [], unread: []}' "$(dated 3 </dev/null)"
check "a cooldown that is not a number of days fails" '.status != 0' \
  "$(status=0; dated three </dev/null >/dev/null 2>&1 || status=$?; jq -cn --argjson status "$status" '{$status}')"
rm -rf "$npm_cache"

echo
echo "reading as the App"
# policy.read_as, with configs of the test's own. KOGUT_CONFIG is set after
# lib.sh is sourced, and the App's key points nowhere, so nothing reaches GitHub.
ra_dir="$(mktemp -d)"
ra_fixture="$PWD/tests/fixtures/read-as.json"
jq 'del(.policy.read_as)' kogut.config.json >"$ra_dir/none.json"
jq '.policy.read_as = "app"' kogut.config.json >"$ra_dir/app.json"
jq '.policy.read_as = "both"' kogut.config.json >"$ra_dir/bad.json"
read_as_of() { bash -c 'source scripts/lib.sh; KOGUT_CONFIG="$1"; kogut_read_as' _ "$1" 2>&1 | jq -Rs .; }
check "reads go as the owner unless the config says app" \
  '. == ["owner\n", "app\n"]' "$(printf '%s %s' "$(read_as_of "$ra_dir/none.json")" "$(read_as_of "$ra_dir/app.json")" | jq -s .)"
check "any other value is refused" \
  'contains("policy.read_as must be \"owner\" or \"app\", not \"both\"")' "$(read_as_of "$ra_dir/bad.json")"
grants_of() { bash -c 'source scripts/lib.sh; kogut_read_grants "$1"' _ "$(jq -c ".$1" "$ra_fixture")"; }
check "a read token asks for what the App was granted, at read level and never more" \
  '. == {metadata: "read", contents: "read", pull_requests: "read", issues: "read", actions: "read"}' "$(grants_of granted)"
check "once granted, administration, secrets and alerts are read too, still at read level" \
  'keys == ["actions", "administration", "contents", "issues", "metadata", "pull_requests", "secrets", "vulnerability_alerts"]
   and all(.[]; . == "read")' "$(grants_of granted_all)"
env_of() {
  KOGUT_APP_KEY=/nonexistent bash -c 'unset GH_TOKEN; source scripts/lib.sh; KOGUT_CONFIG="$1"
    kogut_read_env flakemetry; echo "GH_TOKEN=${GH_TOKEN-unset}"' _ "$1" 2>&1 | jq -Rs .
}
check "reading as the owner leaves gh as it was" '. == "GH_TOKEN=unset\n"' "$(env_of "$ra_dir/none.json")"
check "without a read token the caller stops, and gh is never left to the owner's login" \
  'contains("private key is missing") and (contains("GH_TOKEN=") | not)' "$(env_of "$ra_dir/app.json")"

# collect.sh in a copy, with the read token and gh faked. The fake logs the
# token each call carries and answers as GitHub answers the App's read token
# today: no administration, secrets or Dependabot alerts, and the repository's
# settings left out.
mkdir "$ra_dir/bin" "$ra_dir/copy"
cp -R scripts "$ra_dir/copy/"
echo 'kogut_app_read_token() { [ -z "${FAKE_REFUSE:-}" ] || die "GitHub refused a read token for $*"; echo read-token; }' \
  >>"$ra_dir/copy/scripts/lib.sh"
cat >"$ra_dir/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "${GH_TOKEN:-no-token} $(tr '\n' ' ' <<<"$*")" >>"$GH_LOG"
filter="" limit="" prev=""
for arg in "$@"; do
  [ "$prev" != --jq ] || filter="$arg"
  [ "$prev" != --limit ] || limit="$arg"
  prev="$arg"
done
answer() { jq -rc --arg k "$1" ".responses[\$k] | ${filter:-.}" "$FIXTURE"; }
refuse() {
  echo "{\"message\": \"$2\"}"
  echo "gh: $2 (HTTP $1)" >&2
  exit 1
}
app() { [ -n "${GH_TOKEN:-}" ]; }
case "$*" in
  *"/pulls/"*"/files?"*) jq -rc "(.responses.pr_files // []) | ${filter:-.}" "$FIXTURE" ;;
  *"/protection/required_status_checks"*)
    if app; then refuse 403 "Resource not accessible by integration"; fi
    refuse 404 "Branch not protected" ;;
  *"/dependabot/alerts"*) if app; then refuse 403 "Resource not accessible by integration"; fi; answer alerts ;;
  *"/actions/secrets"*) if app; then refuse 403 "Resource not accessible by integration"; fi; answer secrets ;;
  *"/environments/release/secrets"*) if app; then refuse 403 "Resource not accessible by integration"; fi; answer environment_secrets ;;
  *"/environments/"*"/secrets"*) if app; then refuse 403 "Resource not accessible by integration"; fi; answer secrets ;;
  *"/environments?"*) answer environments ;;
  *"/rules/branches/"*) answer rules ;;
  *"status=startup_failure"*) answer startup_failures ;;
  *"/runs?per_page="*) answer startup_runs ;;
  *"/runs?"*) answer runs ;;
  *"/actions/workflows?"*) answer workflows ;;
  *"/contents/.github/workflows/"*)
    if [ -n "${FAKE_WORKFLOW_FAIL:-}" ]; then refuse 502 "Bad Gateway"; fi
    jq -er '.responses.workflow_file // empty' "$FIXTURE" || refuse 404 "Not Found" ;;
  *"/contents/"*"-lock."*"?ref="*)
    if [ -n "${FAKE_LOCK_FAIL:-}" ]; then refuse 502 "Bad Gateway"; fi
    ref="$(sed -E 's/.*\?ref=([0-9a-f]+).*/\1/' <<<"$*")"
    jq -ec --arg r "$ref" '.responses.lockfiles[$r] // empty' "$FIXTURE" || refuse 404 "Not Found" ;;
  *"/contents/"*) refuse 404 "Not Found" ;;
  *"/commits/"*) answer commit ;;
  *"refs(refPrefix"*) answer refs ;;
  *"latestRelease"*) answer release_list ;;
  *"history(path:"*) answer changeset_text ;;
  *"history(first: 1"*) if [ -n "${FAKE_DOCS_FAIL:-}" ]; then refuse 502 "Bad Gateway"; fi; answer docs_list ;;
  *"isBinary"*) answer docs_text ;;
  *graphql*) if [ -n "${FAKE_PULLS_FAIL:-}" ]; then refuse 502 "Bad Gateway"; fi; answer pulls ;;
  "pr view "*)
    if [ -n "${FAKE_KOGUT_FAIL:-}" ]; then refuse 502 "Bad Gateway"; fi
    jq -ec --argjson n "$3" '.responses.kogut_prs[]? | select(.number == $n)' "$FIXTURE" ||
      refuse 404 "Could not resolve to a PullRequest with the number of $3." ;;
  # kogut's PRs with their timelines, as many as --limit lets through, as GitHub does.
  "pr list"*"--author"*) jq -c --argjson l "${limit:-30}" '(.responses.kogut_prs // [])[:$l]' "$FIXTURE" ;;
  "issue list"*"--label kogut-task"*) jq -c '.responses.tasks // []' "$FIXTURE" ;;
  "issue list"*) answer list ;;
  # The first page of an issue's events, or every one when asked, each filtered on its own.
  *"/issues/"*"/events?"*)
    pages=1
    case " $* " in *" --paginate "*) pages=100 ;; esac
    jq -rc "(.responses.event_pages // [])[:$pages][] | ${filter:-.}" "$FIXTURE" ;;
  "pr list"*) if jq -e '.responses.prs' "$FIXTURE" >/dev/null; then answer prs; else answer list; fi ;;
  "api repos/"*) if app; then answer repo_as_app; else answer repo; fi ;;
  *) refuse 404 "Not Found" ;;
esac
EOF
# npm's registry, as releases.sh asks it: the packages of .responses.npm, each a
# map of versions to dates, and 404 for any other.
cat >"$ra_dir/bin/curl" <<'EOF'
#!/bin/bash
out="" prev=""
for arg in "$@"; do
  [ "$prev" != -o ] || out="$arg"
  prev="$arg"
done
echo "npm ${prev##*/}" >>"$GH_LOG"
if jq -ec --arg n "${prev##*/}" '.responses.npm[$n] // empty | {time: ., versions: .}' "$FIXTURE" >"$out"; then printf 200; else printf 404; fi
EOF
chmod +x "$ra_dir/bin/gh" "$ra_dir/bin/curl"
# ra_collect <config> [refuse]: collects flakemetry; the outcome is {status, state, log, err}.
ra_collect() {
  local status=0
  cp "$1" "$ra_dir/copy/kogut.config.json"
  rm -f "$ra_dir/state.json"
  : >"$ra_dir/gh.log"
  env -u GH_TOKEN FAKE_REFUSE="${2:-}" GH_LOG="$ra_dir/gh.log" FIXTURE="$ra_fixture" KOGUT_STATE="$ra_dir/state.json" \
    PATH="$ra_dir/bin:$PATH" "$ra_dir/copy/scripts/collect.sh" flakemetry >/dev/null 2>"$ra_dir/err" || status=$?
  [ -s "$ra_dir/state.json" ] || echo null >"$ra_dir/state.json"
  jq -n --argjson status "$status" --slurpfile state "$ra_dir/state.json" --rawfile log "$ra_dir/gh.log" --rawfile err "$ra_dir/err" \
    '{status: $status, state: $state[0], log: ($log | split("\n") | map(select(. != ""))), err: $err}'
}
ra_owner="$(ra_collect "$ra_dir/none.json")"
ra_app="$(ra_collect "$ra_dir/app.json")"
check "by default every read goes with the owner's login, as before" \
  '.status == 0 and (.log | length > 10 and all(startswith("no-token ")))
   and (.state.repos[0] | .alerts.status == "ok" and .secrets.status == "ok" and .branches.status == "ok"
     and .required_checks_unread == false and .repo.allow_auto_merge == true)' "$ra_owner"
check "a secret kept in an environment is listed with the repository's, under its environment's name" \
  '.state.repos[0].secrets == {status: "ok", items: [{name: "release/RELEASE_PAT", updated_at: "2026-08-01T00:00:00Z"}]}' "$ra_owner"
check "with read_as app every read carries the App's read token" \
  '.status == 0 and (.log | length > 10 and all(startswith("read-token ")))' "$ra_app"
check "what the App may not read is recorded as unreadable, and what it may is read" \
  '.state.repos[0] | .alerts.status == "unavailable" and .secrets.status == "unavailable"
   and .required_checks == ["ci"] and .required_checks_unread and .branches == {status: "unavailable", items: []}
   and .repo.allow_auto_merge == null and .workflows[0].name == "CI"' "$ra_app"
check "unreadable settings are no hygiene gap, and unreadable alerts still say so" \
  '.repos[0].hygiene_issues | (any(.[]; test("auto-merge is disabled|branches are not deleted|no required status checks")) | not)
   and index("Dependabot alerts could not be read") != null' \
  "$(jq '.state' <<<"$ra_app" | KOGUT_NOW=2026-11-12T12:00:00Z jq -f scripts/signals.jq)"
check "a refused read token leaves the repository unread, with no call to GitHub at all" \
  '.status == 0 and .log == [] and (.state.repos[0].error | contains("refused a read token for flakemetry"))' \
  "$(ra_collect "$ra_dir/app.json" yes)"
check "an unknown read_as stops collect.sh before it reads anything" \
  '.status != 0 and .log == [] and .state == null and (.err | contains("policy.read_as must be"))' \
  "$(ra_collect "$ra_dir/bad.json")"
check "a setting GitHub did not show is no gap, and one that is off still is" \
  '(repo("alpha") | .hygiene_issues == []) and (repo("beta") | any(.hygiene_issues[]; . == "auto-merge is disabled"))' \
  "$(jq '(.repos[] | select(.name == "alpha") | .repo) |= (.allow_auto_merge = null | .delete_branch_on_merge = null)
    | (.repos[] | select(.name == "beta") | .repo.allow_auto_merge) = false' tests/fixtures/state.json |
    KOGUT_NOW=2026-10-30T12:00:00Z jq -f scripts/signals.jq)"
# The same collect.sh and fake gh, on the read-as fixture changed by a jq
# program, as the owner; FAKE_DOCS_FAIL makes the docs listing fail, and
# FAKE_WORKFLOW_FAIL, FAKE_PULLS_FAIL and FAKE_KOGUT_FAIL, set by the caller,
# the read of the workflow file, of Dependabot's PRs and of each of kogut's.
nc_collect() {
  jq "$1" "$ra_fixture" >"$ra_dir/changed.json"
  cp "$ra_dir/none.json" "$ra_dir/copy/kogut.config.json"
  rm -f "$ra_dir/state.json"
  : >"$ra_dir/gh.log"
  env -u GH_TOKEN FAKE_DOCS_FAIL="${2:-}" FAKE_WORKFLOW_FAIL="${FAKE_WORKFLOW_FAIL:-}" FAKE_PULLS_FAIL="${FAKE_PULLS_FAIL:-}" \
    FAKE_KOGUT_FAIL="${FAKE_KOGUT_FAIL:-}" \
    GH_LOG="$ra_dir/gh.log" FIXTURE="$ra_dir/changed.json" KOGUT_STATE="$ra_dir/state.json" \
    PATH="$ra_dir/bin:$PATH" "$ra_dir/copy/scripts/collect.sh" flakemetry >/dev/null 2>"$ra_dir/err" || true
  [ -s "$ra_dir/state.json" ] || echo null >"$ra_dir/state.json"
  jq -n --slurpfile state "$ra_dir/state.json" --rawfile log "$ra_dir/gh.log" \
    '{state: $state[0], log: ($log | split("\n") | map(select(. != "")))}'
}
nc_calls='def calls($s): [.log[] | select(contains($s))];'
check "collect.sh lists the refusals once, then reads on every branch the runs of each active workflow they name" \
  "$nc_calls"' (.state.repos[0].startup | .status == "ok" and (.runs | keys) == ["1"] and (.runs["1"] | map(.id)) == [51, 52, 50]
     and .runs["1"][0] == {id: 51, event: "pull_request_target", status: "completed", conclusion: "startup_failure",
       created_at: "2026-11-11T10:00:00Z", head_branch: "dependabot/npm_and_yarn/a", url: "https://github.com/example/flakemetry/actions/runs/51"})
   and (calls("status=startup_failure") | length) == 1
   and (calls("/runs?per_page=") | length == 1 and (.[0] | contains("/workflows/1/runs?per_page=")))' "$ra_owner"
check "collect.sh reads who labelled a task from every page of its events" \
  '.state.repos[0].tasks | map({number, labeled}) == [{number: 4, labeled: [
     {actor: "example", at: "2026-11-01T10:00:00Z"}, {actor: "stranger", at: "2026-11-02T10:00:00Z"}]}]' \
  "$(nc_collect 'def labelled($who; $at): {event: "labeled", label: {name: "kogut-task"}, actor: {login: $who}, created_at: $at};
    .responses.tasks = [{number: 4, title: "a task", body: "", author: {login: "example"}, url: "https://example.com/4", comments: []}]
    | .responses.event_pages = [[labelled("example"; "2026-11-01T10:00:00Z"), {event: "closed"}], [labelled("stranger"; "2026-11-02T10:00:00Z")]]')"
check "and the signals find the workflow GitHub refuses to start" \
  '.repos[0].ci_startup.workflows | length == 1 and (.[0] | del(.held) == {id: 1, name: "CI", path: ".github/workflows/ci.yml",
     action: null, streak: 2, of_runs: 3, since: "2026-11-10T10:00:00Z", last_started_at: "2026-11-09T10:00:00Z",
     branches: 2, events: ["pull_request_target"],
     latest_run: {id: 51, event: "pull_request_target", created_at: "2026-11-11T10:00:00Z", url: "https://github.com/example/flakemetry/actions/runs/51"},
     scope: "repository", flagged: true})' \
  "$(jq '.state' <<<"$ra_owner" | KOGUT_NOW=2026-11-12T12:00:00Z jq -f scripts/signals.jq)"
check "a workflow whose default branch started after its newest refusal costs no second call" \
  "$nc_calls"' .state.repos[0].startup == {status: "ok", runs: {}} and calls("/runs?per_page=") == []' \
  "$(nc_collect '.responses.runs = {workflow_runs: [{id: 60, event: "push", status: "completed", conclusion: "success",
    created_at: "2026-11-12T00:00:00Z", run_attempt: 1, head_sha: "1111111111111111111111111111111111111111", html_url: "u60"}]}')"
check "at most five workflows are read, newest refusal first, and then the read is partial" \
  "$nc_calls"' (.state.repos[0].startup | .status == "partial" and (.runs | keys) == ["3", "4", "5", "6", "7"])
   and (calls("/runs?per_page=") | length) == 5' \
  "$(nc_collect '.responses.workflows = {workflows: [range(1; 8) | {id: ., name: "W\(.)", path: ".github/workflows/w\(.).yml", state: "active"}]}
    | .responses.startup_failures = {workflow_runs: [range(1; 8) | {id: (50 + .), workflow_id: ., conclusion: "startup_failure",
        created_at: "2026-11-0\(.)T10:00:00Z"}]}')"
check "refusals or a workflow's runs that cannot be read leave the read unavailable" \
  '[.[] | .state.repos[0].startup] == [{status: "unavailable", runs: {}}, {status: "unavailable", runs: {}}]' \
  "$({ nc_collect '.responses.startup_failures = null'; nc_collect 'del(.responses.startup_runs)'; } | jq -cs .)"
check "collect.sh reads README, CONTRIBUTING and docs/ within the caps, never a decision record, and keeps only paths and Node majors" \
  "$nc_calls"' (.state.repos[0].docs == {status: "ok", files: [{path: "README.md", node: [{major: 24, pin: true}]},
       {path: "docs/guide/setup.md", node: [{major: 22, pin: false}]}], read: 3, skipped: 2})
   and (.state | tojson | contains("SENTINEL") | not)
   and (calls("isBinary") | length == 1 and (.[0] | contains("-f f0=main:README.md -f f1=main:docs/guide/deep/more.md -f f2=main:docs/guide/setup.md ")
     and (contains("CONTRIBUTING") or contains("adr/") or contains("odd") | not)))' "$ra_owner"
check "collect.sh keeps the last commit date of the social preview and of its page" \
  '.state.repos[0].social_preview == {status: "ok", html: true, png: true, html_at: "2026-11-10T10:26:36Z", png_at: "2026-11-01T16:07:22Z"}' "$ra_owner"
check "with read_as app the docs and the refusals are read with the App's read token too" \
  "$nc_calls"' (calls("history(first: 1") + calls("isBinary") + calls("status=startup_failure") + calls("/runs?per_page="))
     | length == 4 and all(.[]; startswith("read-token "))' "$ra_app"
check "a docs listing that fails leaves the docs and the preview unavailable, and reads no document" \
  "$nc_calls"' (.state.repos[0] | .docs == {status: "unavailable", files: [], read: 0, skipped: 0} and .social_preview == {status: "unavailable"})
   and calls("isBinary") == []' "$(nc_collect '.' yes)"
check "documents that cannot be read leave the docs unavailable, and the preview as read" \
  '.state.repos[0] | .docs.status == "unavailable" and .social_preview.status == "ok"' "$(nc_collect 'del(.responses.docs_text)')"
check "without README, CONTRIBUTING or docs/ nothing is read, and there is nothing to judge" \
  "$nc_calls"' .state.repos[0].docs == {status: "ok", files: [], read: 0, skipped: 0} and calls("isBinary") == []' \
  "$(nc_collect '.responses.docs_list.data.repository |= (.readme = null | .contributing = null | .docs = null)')"
# Runs GitHub lists under main by the branch's name, some from a fork's own main.
nc_fork='def run($id; $by; $c): {id: $id, event: (if $by == "fork" then "pull_request" else "push" end), status: "completed", conclusion: $c,
    created_at: (1794000000 + $id * 60 | todate), run_attempt: 1, head_sha: ("1" * 40), html_url: "u\($id)",
    repository: {full_name: "example/flakemetry"}, head_repository: {full_name: "\(if $by == "fork" then "stranger" else "example" end)/flakemetry"}};'
nc_forks="$({ nc_collect "$nc_fork"' .responses.runs = {workflow_runs: [run(3; "fork"; "failure"), run(2; "fork"; "failure"), run(1; "own"; "success")]}'
  nc_collect "$nc_fork"' .responses.runs = {workflow_runs: [run(3; "fork"; "success"), run(2; "own"; "failure"), run(1; "own"; "failure")]}'
  nc_collect "$nc_fork"' .responses.runs = {workflow_runs: ([range(40; 2; -1) | run(.; "fork"; "success")] + [run(2; "own"; "failure"), run(1; "own"; "failure")])}'
  } | jq -cs .)"
check "a run from a fork's own main neither makes the default branch red nor hides that it is" \
  '[.[] | .repos[0].ci_failing | map([.name, .failing_streak, .latest_run.id])] == [[], [["CI", 2, 2]], [["CI", 2, 2]]]' \
  "$(jq -c '.[].state' <<<"$nc_forks" | while IFS= read -r s; do
    KOGUT_NOW=2026-11-12T12:00:00Z jq -f scripts/signals.jq <<<"$s"
  done | jq -cs .)"
check "a longer page is read only when a fork's runs took places on a full one" \
  '[.[] | [.log[] | select(contains("/workflows/1/runs?branch=")) | capture("per_page=(?<n>[0-9]+)").n]] == [["30"], ["30"], ["30", "100"]]' "$nc_forks"
# The workflow red on the head of main, with its file read whole, not on main
# (404), or not read at all (502). The file deploys to Pages.
nc_red='.responses.runs = {workflow_runs: [{id: 60, event: "push", status: "completed", conclusion: "failure",
    created_at: "2026-11-11T00:00:00Z", run_attempt: 1, head_sha: "1111111111111111111111111111111111111111", html_url: "u60"}]}'
nc_pages="$nc_red"' | .responses.workflow_file = "on:\n  push:\n  workflow_dispatch:\n  schedule:\n    - cron: \"0 3 * * *\"\nconcurrency:\n  group: pages\n  cancel-in-progress: true\njobs:\n  deploy:\n    steps:\n      - uses: actions/deploy-pages@v4\n"'
nc_flags='.state.repos[0].workflows[0] | {file, dispatchable, scheduled, cancels, pages}'
nc_read="$(nc_collect "$nc_pages")"
nc_missing="$(nc_collect "$nc_red")"
nc_unread="$(FAKE_WORKFLOW_FAIL=yes nc_collect "$nc_pages")"
check "collect.sh records a workflow file it read, with what the file says" \
  "$nc_flags"' == {file: "ok", dispatchable: true, scheduled: true, cancels: true, pages: true}' "$nc_read"
check "a workflow file GitHub says is not on main is missing, and says nothing" \
  "$nc_flags"' == {file: "missing", dispatchable: false, scheduled: false, cancels: false, pages: false}' "$nc_missing"
check "a read of the workflow file that fails leaves it unread, not a file without those lines" \
  "$nc_flags"' == {file: "unread", dispatchable: false, scheduled: false, cancels: false, pages: false}' "$nc_unread"
check "so a Pages workflow whose file could not be read is neither retried nor started, and one read whole is started afresh" \
  '[.[] | .repos[0].ci_failing[0] | {action: .action.name, unread: (.held // "" | startswith("its workflow file could not be read"))}]
     == [{action: "dispatch", unread: false}, {action: "rerun", unread: false}, {action: null, unread: true}]' \
  "$(for s in "$nc_read" "$nc_missing" "$nc_unread"; do
    jq '.state' <<<"$s" | KOGUT_NOW=2026-11-12T12:00:00Z jq -f scripts/signals.jq
  done | jq -cs .)"
# How a push starts the workflow, in the forms GitHub takes for it.
nc_push="$(for f in 'on: push\n' 'on: [pull_request, push]\n' 'on:\n  - push\n' \
  'on:\n  push:\n    branches: [main] # paths: none\n  pull_request:\n    paths: [src/**]\njobs:\n  push:\n    paths: x\n' \
  'on:\n  schedule:\n    - cron: \"0 3 * * *\"\n  push:\n    branches: [main]\n    paths-ignore:\n      - docs/**\n' 'on: {push: {paths: [src/**]}}\n' \
  'on:\n  workflow_dispatch:\n    inputs:\n      push:\n        type: string\njobs:\n  push:\n    runs-on: x\n'; do
  nc_collect "$nc_red"' | .responses.workflow_file = "'"$f"'"'
done | jq -cs .)"
check "collect.sh records whether every push starts a workflow, only some paths, or none" \
  '[.[].state.repos[0].workflows[0].push] == ["every", "every", "every", "every", "paths", "paths", null]' "$nc_push"
# What the file's workflow_dispatch declares: nothing, an input, inputs in a
# form dispatch-inputs.awk does not read, and such a form in a file without any.
nc_inputs="$(for f in 'on:\n  workflow_dispatch:\n' \
  'on:\n  workflow_dispatch:\n    inputs:\n      dry-run:\n        type: boolean\n        default: true\n' \
  'on:\n  workflow_dispatch:\n    inputs:\n      target:\n        type: choice\n        options: [testpypi, pypi]\n' \
  '\"on\": [workflow_dispatch]\n' 'on: [push]\nenv:\n  inputs: none\n'; do
  nc_collect "$nc_red"' | .responses.workflow_file = "'"$f"'"'
done | jq -cs .)"
check "collect.sh records whether a workflow started by hand takes inputs, and one it cannot read with certainty does" \
  '[.[].state.repos[0].workflows[0] | [.dispatchable, .inputs]]
     == [[true, false], [true, true], [true, true], [true, false], [false, false]]' "$nc_inputs"
check "GitHub's own dynamic workflows have no file, and none is requested" \
  "$nc_calls"' (.state.repos[0].workflows[0] | .file == "missing" and .dispatchable == false) and calls("/contents/dynamic/") == []' \
  "$(nc_collect '.responses.workflows.workflows[0].path = "dynamic/dependabot/dependabot-updates"')"
# A Dependabot PR behind main, and its head commit and comments as the GraphQL
# read returns them, or not.
# Dependabot Updates runs with their titles, newest first, and the causes their
# logs gave, laid in the cache collect.sh reads them from. 105 is a group whose
# table names two of its three packages and one it did not name, 104 a single
# update whose table named none, 103 a group whose table names none of its own,
# and 101 an error of another kind.
nc_np_run() { printf '{id: %s, status: "completed", conclusion: "%s", created_at: "2026-11-11T10:0%s:00Z", run_attempt: 1, html_url: "https://github.com/example/flakemetry/actions/runs/%s", display_title: "%s"}' "$1" "$2" "${1#10}" "$1" "$3"; }
nc_np='.responses.workflows = {workflows: [{id: 7, name: "Dependabot Updates", path: "dynamic/dependabot/dependabot-updates", state: "active"}]}
  | .responses.runs = {workflow_runs: ['"$(nc_np_run 105 failure 'npm_and_yarn in / for css-what, nth-check, semver - Update #5'),
    $(nc_np_run 104 failure 'npm_and_yarn in /app for ws - Update #4'), $(nc_np_run 103 failure 'npm_and_yarn in /docs for qs, glob - Update #3'),
    $(nc_np_run 102 success 'npm_and_yarn in / for semver - Update #2'), $(nc_np_run 101 failure 'npm_and_yarn in /app for minimist - Update #1'),
    $(nc_np_run 100 success 'npm_and_yarn in / for css-what - Update #0')"']}'
nc_np_table="$(cat "$ra_dir/copy/scripts/causes.jq" "$ra_dir/copy/scripts/run-cause.sh" | cksum | awk '{ print $1 }')"
mkdir -p "$ra_dir/copy/.kogut/causes"
nc_np_cause() { echo "$2" >"$ra_dir/copy/.kogut/causes/flakemetry-$1-1-$nc_np_table.json"; }
nc_np_cause 105 '{"kind": "dependabot", "signature": "security-update-not-possible", "packages": ["css-what", "nth-check", "outsider"]}'
nc_np_cause 104 '{"kind": "dependabot", "signature": "security-update-not-possible"}'
nc_np_cause 103 '{"kind": "dependabot", "signature": "security-update-not-possible", "packages": ["other"]}'
nc_np_cause 101 '{"kind": "unknown", "signature": null}'
nc_np_states="$({ nc_collect "$nc_np"; nc_collect "$nc_np"' | .responses.runs.workflow_runs |= map(select(.id != 103))'; } | jq -cs 'map(.state)')"
check "collect.sh takes from a group's table only the packages its title names, and from a single update's the one it names" \
  '.[1].repos[0].dependabot_updates == {status: "ok", not_possible: [
     {ecosystem: "npm_and_yarn", directory: "/", package: "css-what", run: {id: 105, at: "2026-11-11T10:05:00Z", url: "https://github.com/example/flakemetry/actions/runs/105"}},
     {ecosystem: "npm_and_yarn", directory: "/", package: "nth-check", run: {id: 105, at: "2026-11-11T10:05:00Z", url: "https://github.com/example/flakemetry/actions/runs/105"}},
     {ecosystem: "npm_and_yarn", directory: "/app", package: "ws", run: {id: 104, at: "2026-11-11T10:04:00Z", url: "https://github.com/example/flakemetry/actions/runs/104"}}]}' "$nc_np_states"
check "a group whose table names none of its packages leaves the reading partial" \
  '.[0].repos[0].dependabot_updates | .status == "partial" and ([.not_possible[].package] == ["css-what", "nth-check", "ws"])' "$nc_np_states"
check "and no name from a table reaches the snapshot, nor the packages in the workflow's cause" \
  'all(.[]; (tostring | contains("outsider") | not)
     and .repos[0].workflows[0].cause == {kind: "dependabot", signature: "security-update-not-possible"})' "$nc_np_states"
# A full page of Dependabot's runs, the oldest from 2026-11-02, and medium alerts
# from before and after it; then one run fewer, which is all there are.
nc_np_full='.responses.workflows = {workflows: [{id: 7, name: "Dependabot Updates", path: "dynamic/dependabot/dependabot-updates", state: "active"}]}
  | .responses.runs = {workflow_runs: [range(100; 0; -1) | {id: ., status: "completed", conclusion: "success",
      created_at: (1793577600 + . * 3600 | todate), run_attempt: 1, html_url: "u\(.)", display_title: "npm_and_yarn in / for zod - Update #\(.)"}]}
  | .responses.alerts = [{number: 1, created_at: "2026-11-05T00:00:00Z", html_url: "a1", dependency: {manifest_path: "package-lock.json", package: {name: "glob"}},
      security_advisory: {severity: "medium", summary: "s"}, security_vulnerability: {first_patched_version: null, vulnerable_version_range: "< 2"}}]'
nc_np_read="$({ nc_collect "$nc_np_full"' | .responses.alerts[0].created_at = "2026-10-20T00:00:00Z"'; nc_collect "$nc_np_full"
  nc_collect "$nc_np_full"' | .responses.alerts[0].created_at = "2026-10-20T00:00:00Z" | .responses.runs.workflow_runs |= .[:99]'; } | jq -cs .)"
check "collect.sh reads 100 of Dependabot's runs, keeps run_window of them, and says how far back a full page goes" \
  '(.[0].log | [.[] | select(contains("/workflows/7/runs?"))] | length == 1 and (.[0] | contains("per_page=100")))
     and (.[0].state.repos[0] | (.runs["7"] | length) == 30
       and .dependabot_updates == {status: "ok", not_possible: [], oldest_run_at: "2026-11-02T01:00:00Z"})
     and (.[2].state.repos[0].dependabot_updates | has("oldest_run_at") | not)' "$nc_np_read"
check "an open alert older than the oldest run read leaves Dependabot's word on it partial, and no other does" \
  '[.[] | .repos[0].alerts.not_possible_status] == ["partial", "ok", "ok"]' \
  "$(jq -c '.[].state' <<<"$nc_np_read" | while IFS= read -r s; do
    KOGUT_NOW=2026-11-12T12:00:00Z jq -f scripts/signals.jq <<<"$s"
  done | jq -cs .)"
nc_dep='.responses.prs = [{number: 5, title: "chore(deps-dev): bump vitest from 5.1.1 to 5.1.2", body: "",
    author: {login: "app/dependabot"}, isDraft: false, createdAt: "2026-11-01T00:00:00Z", mergeable: "MERGEABLE",
    mergeStateStatus: "BEHIND", statusCheckRollup: [], headRefName: "dependabot/npm_and_yarn/vitest-5.1.2",
    headRefOid: "2222222222222222222222222222222222222222", baseRefName: "main", url: "https://github.com/example/flakemetry/pull/5"}]
  | .responses.pulls.data.repository.pullRequests.nodes = [{number: 5, author: {login: "dependabot"},
    commits: {nodes: [{commit: {committedDate: "2026-11-02T00:00:00Z", message: "Bump vitest",
      authors: {nodes: [{user: {login: "dependabot[bot]"}}]}}}]}, comments: {nodes: []}}]'
nc_timeline="$({ nc_collect "$nc_dep"; FAKE_PULLS_FAIL=yes nc_collect "$nc_dep"
  nc_collect "$nc_dep"' | .responses.pulls.data.repository.pullRequests.nodes = []'; } | jq -cs 'map(.state)')"
check "collect.sh marks a Dependabot PR whose timeline the read failed to return, and only that one" \
  '[.[] | .repos[0].prs[0] | {timeline_unread, head_committed_at}]
     == [{timeline_unread: null, head_committed_at: "2026-11-02T00:00:00Z"},
         {timeline_unread: true, head_committed_at: null}, {timeline_unread: true, head_committed_at: null}]' "$nc_timeline"
check "and only a PR whose timeline was read gets its command" \
  '[.[] | .repos[0].dependabot_prs[0] | .command.name] == ["rebase", null, null]' \
  "$(jq -c '.[]' <<<"$nc_timeline" | while IFS= read -r s; do
    KOGUT_NOW=2026-11-12T12:00:00Z jq -f scripts/signals.jq <<<"$s"
  done | jq -cs .)"
# Dependabot's PRs and what they lock: #1 and #2 change one lockfile from one
# base, #3 a lockfile and a script, #4 a workflow, and #5 a lockfile in which
# npm does not know a release.
nc_carried='def lock($p): {lockfileVersion: 3, packages: ($p | with_entries(.key |= "node_modules/" + .) | map_values({version: .}))};
  def open($n; $files): {number: $n, author: {login: "dependabot"}, baseRefOid: ("a" * 40), files: {totalCount: ($files | length),
    nodes: [$files[] | {path: ., changeType: "MODIFIED"}]}, commits: {nodes: [{commit: {committedDate: "2026-11-11T00:00:00Z", message: "Bump",
    authors: {nodes: [{user: {login: "dependabot[bot]"}}]}}}]}, comments: {nodes: []}};
  .responses.prs = [range(1; 6) | {number: ., title: "chore(deps-dev): bump vite from 8.3.7 to 8.3.8", body: "", author: {login: "app/dependabot"},
    isDraft: false, createdAt: "2026-10-01T00:00:00Z", mergeable: "MERGEABLE", mergeStateStatus: "CLEAN", statusCheckRollup: [],
    headRefName: "dependabot/npm_and_yarn/x-\(.)", headRefOid: ("\(.)" * 40), baseRefName: "main", url: "https://github.com/example/flakemetry/pull/\(.)"}]
  | .responses.pulls.data.repository.pullRequests.nodes = [open(1; ["package.json", "package-lock.json"]), open(2; ["package-lock.json"]),
      open(3; ["package-lock.json", "build.js"]), open(4; [".github/workflows/ci.yml"]), open(5; ["package-lock.json"])]
  | .responses.lockfiles = ({("a" * 40): {vite: "8.3.7", qs: "6.1.0"}, ("1" * 40): {vite: "8.3.8", rolldown: "1.2.19", qs: "6.1.0"},
      ("2" * 40): {vite: "8.3.8", qs: "6.1.0"}, ("3" * 40): {vite: "8.3.8"}, ("5" * 40): {vite: "8.3.8", gone: "1.0.0"}} | map_values(lock(.)))
  | .responses.npm = {vite: {"8.3.8": "2026-10-20T00:00:00.000Z"}, rolldown: {"1.2.19": "2026-11-11T08:00:00.000Z"}}'
nc_locks="$(KOGUT_NOW=2026-11-12T12:00:00Z nc_collect "$nc_carried")"
nc_locks_failed="$(FAKE_LOCK_FAIL=yes nc_collect "$nc_carried")"
check "collect.sh dates every release an npm PR of Dependabot's newly locks, the ones its title does not name too" \
  '[.state.repos[0].prs[] | select(.number == (1, 2)) | .new_releases | [.lockfiles, .count, .youngest.name, (.recent | map(.name)), .unread]]
     == [[["package-lock.json"], 2, "rolldown", ["rolldown"], []], [["package-lock.json"], 1, "vite", [], []]]' "$nc_locks"
check "a lockfile of the base is read once and npm asked once per package, and nothing is read for a PR that is not only npm's" \
  "$nc_calls"' (calls("package-lock.json?ref=" + "a" * 40) | length) == 1 and (calls("package-lock.json?ref=") | length) == 4
     and (calls("npm ") | sort) == ["npm gone", "npm rolldown", "npm vite"]
     and ([.state.repos[0].prs[] | select(.number == (3, 4)) | .new_releases | [.lockfiles, .unread]]
       == [range(2) | [[], ["what it carries is not only npm releases, or could not be read"]]])
     and (.state.repos[0].prs | all(.[]; has("files") or has("base_sha") | not))' "$nc_locks"
check "so a release out since the PR was opened holds it, an undated one sends it to its head, and one of age holds nothing" \
  '.repos[0].dependabot_prs | map([.number, .in_cooldown, .cooldown.basis, .cooldown_ends])
     == [[1, true, "release", "2026-11-14T08:00:00Z"], [2, false, "release", null], [3, true, "head", "2026-11-14T00:00:00Z"],
         [4, true, "head", "2026-11-14T00:00:00Z"], [5, true, "head", "2026-11-14T00:00:00Z"]]' \
  "$(jq '.state' <<<"$nc_locks" | KOGUT_NOW=2026-11-12T12:00:00Z jq -f scripts/signals.jq)"
check "a lockfile that could not be read is undated, never empty" \
  '[.state.repos[0].prs[] | select(.number == (1, 2, 5)) | .new_releases | .count == 0 and (.unread[0] | startswith("package-lock.json could not be read at the"))]
     == [true, true, true]' "$nc_locks_failed"
# Twelve open kogut PRs, more than a list that carries their timelines may hold,
# each red on a failed run of CI, whose file on main is read whole. The twelfth
# has a follow-up commit and the owner's review after it.
nc_kogut='.responses.prs = [range(1; 13) | {number: ., title: "fix: thing \(.)", body: "", author: {login: "app/kogut-agent"},
    isDraft: false, createdAt: "2026-11-01T00:00:00Z", mergeable: "MERGEABLE", mergeStateStatus: "BLOCKED",
    statusCheckRollup: [{name: "ci", conclusion: "FAILURE", completedAt: "2026-11-02T00:00:00Z",
      detailsUrl: "https://github.com/example/flakemetry/actions/runs/\(700 + .)/job/1", workflowName: "CI"}],
    headRefName: "kogut/thing-\(.)", headRefOid: ("\(. % 10)" * 40), baseRefName: "main",
    url: "https://github.com/example/flakemetry/pull/\(.)"}]
  | .responses.kogut_prs = [range(1; 13) | {number: ., baseRefOid: ("a" * 40), headRefOid: ("\(. % 10)" * 40),
    commits: ([{committedDate: "2026-11-01T00:00:00Z", authors: [{login: "kogut-agent[bot]"}]}]
      + (if . == 12 then [{committedDate: "2026-11-02T00:00:00Z", authors: [{login: "kogut-agent[bot]"}]}] else [] end)),
    reviews: (if . == 12 then [{author: {login: "AKogut"}, state: "CHANGES_REQUESTED", submittedAt: "2026-11-03T00:00:00Z",
      body: "Rename it."}] else [] end),
    comments: []}]
  | .responses.workflow_file = "on:\n  pull_request:\n"'
nc_kogut_read="$(nc_collect "$nc_kogut")"
nc_kogut_failed="$(FAKE_KOGUT_FAIL=yes nc_collect "$nc_kogut")"
nc_kogut_missing="$(nc_collect "$nc_kogut"' | .responses.kogut_prs |= map(select(.number != 5))')"
nc_kogut_signals() { jq '.state' <<<"$1" | KOGUT_NOW=2026-11-12T12:00:00Z jq -f scripts/signals.jq; }
check "collect.sh reads the commits, reviews and comments of every kogut PR, past the tenth too, one call each" \
  "$nc_calls"' ([.state.repos[0].prs[] | select(.timeline_unread != true and (.commits | length) > 0
       and .new_releases.unread == []) | .number] == [range(1; 13)])
   and (calls(" pr view ") | length) == 12 and (calls(" pr list ") | length) == 1' "$nc_kogut_read"
check "a repository without kogut PRs costs no read for them" \
  "$nc_calls"' calls(" pr view ") == [] and (calls(" pr list ") | length) == 1' "$ra_owner"
check "so the signals see the owner's review on the twelfth, and its follow-up commit" \
  '[.repos[0].kogut_prs[] | select(.number == (1, 12)) | {number, needs, attempts, timeline_unread, retry: .retry.runs}]
     == [{number: 1, needs: "fix-ci", attempts: 0, timeline_unread: false, retry: [701]},
         {number: 12, needs: "answer", attempts: 1, timeline_unread: false, retry: null}]' \
  "$(nc_kogut_signals "$nc_kogut_read")"
check "a read that fails leaves a kogut PR's timeline unread, and what it locks, and a PR GitHub did not return only that one" \
  '[.[] | [.state.repos[0].prs[] | select(.timeline_unread == true and .new_releases.unread == ["what the PR locks could not be read"])
     | .number]] == [[range(1; 13)], [5]]' \
  "$(printf '%s\n' "$nc_kogut_failed" "$nc_kogut_missing" | jq -cs .)"
check "an unread kogut PR needs unread, with no retry, and attempts and feedback unknown rather than none" \
  '[.[] | .repos[0].kogut_prs | map(select(.needs == "unread" and .timeline_unread and .retry == null
       and .attempts == null and .feedback == null) | .number)] == [[range(1; 13)], [5]]' \
  "$(for s in "$nc_kogut_failed" "$nc_kogut_missing"; do nc_kogut_signals "$s"; done | jq -cs .)"
check "and the digest says it was not read, apart from the work for kogut" \
  '.[0].text | contains("**kogut PRs not read:** [#5](https://github.com/example/flakemetry/pull/5)\n")
     and (capture("with work for kogut:\\*\\* (?<l>[^\n]*)").l | contains("pull/4)") and (contains("pull/5)") | not))' \
  "$(nc_kogut_signals "$nc_kogut_missing" | jq -c -f scripts/digest.jq)"
ra_plan() {
  jq -c -n -L scripts --argjson d "$1" --argjson texts '{}' \
    --argjson issues '[{"number": 5, "title": "Security: critical and high Dependabot alerts", "url": "u5", "key": "alerts", "body": "old"}]' \
    'include "issues"; plan($d; $issues; $texts; "2026-11-12"; "https://example.com/kogut")'
}
check "the alerts issue stays open while the alerts could not be read" \
  '.[0] | .action == "keep" and .number == 5' \
  "$(ra_plan '{"findings": [], "hygiene": {"dependabot_alerts": "unavailable"}, "runtime": {"judged": true}, "secrets": {"status": "ok"}}')"
check "and closes once they read clean" \
  '.[0] | .action == "close" and (.comment | contains("no critical or high Dependabot alert is open, and no medium one Dependabot cannot update"))' \
  "$(ra_plan '{"findings": [], "hygiene": {"dependabot_alerts": "ok"}, "runtime": {"judged": true}, "secrets": {"status": "ok"}}')"
check "it stays open while a medium alert is open and Dependabot's runs were not read in full" \
  '.[0] | .action == "keep" and .number == 5' \
  "$(ra_plan '{"findings": [], "hygiene": {"dependabot_alerts": "ok"}, "alerts": {"by_severity": {"medium": 1}, "not_possible_status": "partial"}, "runtime": {"judged": true}, "secrets": {"status": "ok"}}')"
check "but not for want of Dependabot's runs once no medium alert is open" \
  '.[0] | .action == "close"' \
  "$(ra_plan '{"findings": [], "hygiene": {"dependabot_alerts": "ok"}, "alerts": {"by_severity": {"low": 1}, "not_possible_status": "partial"}, "runtime": {"judged": true}, "secrets": {"status": "ok"}}')"
echo
echo "merged work that waits for a release"
# changeset.jq on texts built in jq, where \($q) is a single quote.
cs_of() { jq -cn --arg q "'" "$1" | jq -c -f scripts/changeset.jq; }
check "a changeset's frontmatter is read as packages and bumps, quoted or not, each package once at its highest bump" \
  '. == [{added_at: "2026-12-08T11:35:02Z", releases: [{package: "@example/reporter", bump: "minor"}, {package: "@example/sdk", bump: "patch"}, {package: "plain-name", bump: "major"}]},
         {added_at: null, releases: [{package: "x", bump: "patch"}]}]' \
  "$(cs_of '[{text: "---\n\($q)@example/reporter\($q): patch\n\"@example/sdk\": patch\nplain-name: major\n\n@example/reporter: minor\n---\n\nThe summary.\n", at: "2026-12-08T11:35:02Z"},
            {text: "\r\n---\r\n\($q)x\($q): patch\r\n---\r\n", at: "yesterday"}]')"
check "an empty changeset releases nothing" '. == [{added_at: null, releases: []}]' "$(cs_of '[{text: "---\n---\n\nNothing to release.\n", at: null}]')"
check "any other line, or no frontmatter, is read as nothing" \
  'length == 13 and all(.[]; .releases == null)' \
  "$(cs_of '[{text: "---\nx: none\n---\n"}, {text: "---\nX: patch\n---\n"}, {text: "---\n_x: patch\n---\n"}, {text: "---\n.x: patch\n---\n"},
             {text: "---\n# a comment\nx: patch\n---\n"}, {text: "---\nx: patch extra\n---\n"}, {text: "---\n\($q)x\": patch\n---\n"},
             {text: "---\nx: patch\nsummary: hello\n---\n"}, {text: "---\nx: patch\n"}, {text: "x: patch\n"},
             {text: "---\n\($q)@a/b/c\($q): patch\n---\n"}, {text: ("---\n" + ("a" * 215) + ": patch\n---\n")}, {text: null}]')"
check "the answer carries no text from the file" \
  'all(.[]; keys == ["added_at", "releases"]) and (tojson | contains("SENTINEL") | not)' \
  "$(cs_of '[{text: "---\nx: patch\n---\nSENTINEL\n", at: null}, {text: "---\nSENTINEL: patch\n---\n", at: "SENTINEL"}]')"

# The policy on tests/fixtures/release.json, with the clock 8 days after pkgs'
# oldest changeset and 11 after the oldest fix app has not released.
rl_fixture=tests/fixtures/release.json
rl_signals() { KOGUT_NOW="${1:-2026-12-16T12:00:00Z}" jq -c -f scripts/signals.jq; }
rl="$(rl_signals <"$rl_fixture")"
# rl_with <jq program> [clock]: the policy on the fixture changed by the program.
rl_with() { jq -c "$1" "$rl_fixture" | rl_signals "${2:-}"; }
# An open PR as gh pr list gives it, added to a repository of the fixture.
rl_pr='def pr($n; $title; $head; $author; $draft): {number: $n, title: $title, headRefName: $head, author: {login: $author},
    isDraft: $draft, createdAt: "2026-12-15T09:00:00Z", mergeable: "MERGEABLE", statusCheckRollup: [],
    url: "https://github.com/example/pkgs/pull/\($n)"};
  def open_pr($repo; $pr): (.repos[] | select(.name == $repo) | .prs) += [$pr];'
rl_helpers='def r($n): .repos[] | select(.name == $n); def rel($n): r($n).release;
  def release_keys: [.repos[] | .name as $n | .findings[] | select(.kind | startswith("release-")) | "\($n) \(.key)"];'
rl_check() { check "$1" "$rl_helpers $2" "${3:-$rl}"; }
rl_check "changesets that waited release_warn_days with no version PR are a finding, those kogut could not read counted too" \
  'rel("pkgs") | .mechanism == "changesets" and .status == "ok" and .judged and .count == 3 and .unread == 1 and .skipped == 0
     and .oldest_at == "2026-12-08T11:35:02Z" and .warn_days == 7 and .version_prs == [] and .waiting and .flagged'
rl_check "each package is listed once, at its highest bump" \
  'rel("pkgs").packages == [{package: "@example/reporter", bump: "minor"}, {package: "@example/sdk", bump: "patch"}]'
rl_check "an empty changeset releases nothing, so it neither counts nor dates the wait" \
  'rel("pkgs") | .judged and .count == 0 and .oldest_at == null and (.waiting | not) and (.flagged | not)' \
  "$(rl_with '.repos[0].release.changesets.files |= map(select(.releases == []))')"
rl_check "changesets come first in a repository that also publishes releases" 'rel("pkgs") | .mechanism == "changesets" and has("tag") == false'
rl_check "a changeset is a finding release_warn_days after its last commit, and not a second before" \
  '[.[] | rel("pkgs").flagged] == [false, true]' \
  "$(for t in 2026-12-15T11:35:01Z 2026-12-15T11:35:02Z; do rl_signals "$t" <"$rl_fixture"; done | jq -cs .)"
rl_check "so is a change since the latest release" \
  '[.[] | rel("app").flagged] == [false, true]' \
  "$(for t in 2026-12-12T09:59:59Z 2026-12-12T10:00:00Z; do rl_signals "$t" <"$rl_fixture"; done | jq -cs .)"
rl_check "without the setting the wait is 7 days, and the setting moves it" \
  '[.[] | [rel("pkgs"), rel("app") | .flagged]] == [[false, true], [true, true], [false, true], [true, true]]' \
  "$({ rl_with 'del(.policy.release_warn_days)' 2026-12-15T11:35:01Z
       rl_with 'del(.policy.release_warn_days)' 2026-12-15T11:35:02Z
       rl_with '.policy.release_warn_days = 3' 2026-12-11T11:35:01Z
       rl_with '.policy.release_warn_days = 3' 2026-12-11T11:35:02Z; } | jq -cs .)"
rl_check "an open version PR holds the finding: changesets' own title or branch, or the owner's title" \
  'length == 3 and all(.[]; (rel("pkgs") | (.flagged | not) and .waiting and (.version_prs | length) == 1)
     and release_keys == ["app release:unreleased"])' \
  "$(for pr in 'pr(601; "Version Packages"; "changeset-release/main"; "app/github-actions"; false)' \
    'pr(602; "chore: version packages"; "release/2026-12-15"; "example"; false)' \
    'pr(603; "ci: build"; "changeset-release/main"; "example"; true)'; do
    rl_with "$rl_pr open_pr(\"pkgs\"; $pr)"; done | jq -cs .)"
rl_check "a title that only looks like one holds nothing" \
  'rel("pkgs") | .flagged and .version_prs == []' \
  "$(rl_with "$rl_pr open_pr(\"pkgs\"; pr(604; \"docs: version packages\"; \"docs/x\"; \"example\"; false))
    | open_pr(\"pkgs\"; pr(605; \"chore: version packages and more\"; \"x\"; \"example\"; false))")"
rl_check "a release PR in the owner's convention holds the finding for a release, a draft too" \
  'rel("app") | (.flagged | not) and .waiting and .version_prs == [{number: 606, url: "https://github.com/example/pkgs/pull/606",
     draft: true, kogut: false, created_at: "2026-12-15T09:00:00Z"}]' \
  "$(rl_with "$rl_pr open_pr(\"app\"; pr(606; \"chore(release): the changelog for v1.3.0\"; \"chore/release-v1.3.0\"; \"example\"; true))")"
rl_check "features, fixes and breaking changes since the latest release are a finding; docs, chores and an untyped commit do not count" \
  'rel("app") | .mechanism == "release" and .judged and .tag == "v1.2.0" and .compare == "ahead" and .commits_since == 6
     and (.partial | not) and .count == 3 and .by_type == {feat: 1, fix: 1, refactor: 1} and .breaking == 1
     and .oldest_at == "2026-12-05T10:00:00Z" and .flagged'
rl_check "docs, CI, tests, builds and chores since a release ask for none, however old" \
  'rel("quiet") | .judged and .count == 0 and (.waiting | not) and (.flagged | not)'
rl_check "a repository that never released has nothing to judge" 'rel("never") | .mechanism == null and .judged and (.flagged | not)'
rl_check "a tag the default branch moved away from is not judged" \
  'rel("forked") | .compare == "diverged" and (.judged | not) and (.waiting | not) and (.flagged | not)'
rl_check "past the 100 commits read, nothing to release among them is not judged, and something still flags" \
  '[.[] | rel("app") | [.partial, .judged, .flagged]] == [[true, false, false], [true, true, true]]' \
  "$({ rl_with '.repos[1].release.latest |= (.ahead = 150 | .commits |= map(select(.type | IN("docs", "chore", "other"))))'
       rl_with '.repos[1].release.latest.ahead = 150'; } | jq -cs .)"
rl_check "a read that failed, or a snapshot from before releases were read, judges nothing" \
  'length == 2 and all(.[]; (rel("pkgs") | .status == "unavailable" and .mechanism == null and (.judged | not) and (.flagged | not))
     and r("pkgs").findings == [])' \
  "$({ rl_with '.repos[0].release = {status: "unavailable", changesets: null, latest: null}'; rl_with '.repos[0] |= del(.release)'; } | jq -cs .)"
rl_check "changesets that could not be read judge nothing" \
  'rel("pkgs") | .status == "unavailable" and .mechanism == "changesets" and .count == 0 and (.judged | not) and (.flagged | not)' \
  "$(rl_with '.repos[0].release.changesets = {status: "unavailable", files: [], skipped: 1}')"
rl_check "changesets past what one run reads are counted and not judged in full, and the oldest read still flags" \
  'rel("pkgs") | .count == 5 and .skipped == 2 and (.judged | not) and .flagged' "$(rl_with '.repos[0].release.changesets.skipped = 2')"
rl_check "each is one finding with a stable key, whose facts are numbers, dates, a tag and package names" \
  'release_keys == ["pkgs release:pending", "app release:unreleased"]
   and (r("pkgs").findings[] | select(.key == "release:pending") | .auto and .slug == "release-pending"
     and .title == "Release: 3 changesets wait for a version PR"
     and .facts == {count: 3, oldest_at: "2026-12-08T11:35:02Z",
       packages: [{package: "@example/reporter", bump: "minor"}, {package: "@example/sdk", bump: "patch"}], unread: 1, warn_days: 7})
   and (r("app").findings[] | select(.key == "release:unreleased") | .auto and .slug == "release-unreleased"
     and .title == "Release: 3 changes merged since v1.2.0 are not released"
     and .facts == {tag: "v1.2.0", published_at: "2026-11-30T09:00:00Z", url: "https://github.com/example/app/releases/tag/v1.2.0",
       commits_since: 6, partial: false, count: 3, by_type: {feat: 1, fix: 1, refactor: 1}, breaking: 1,
       oldest_at: "2026-12-05T10:00:00Z", warn_days: 7})'
rl_check "one changeset or one change reads as one" \
  '[r("pkgs", "app").findings[].title] == ["Release: 1 changeset waits for a version PR", "Release: 1 change merged since v1.2.0 is not released"]' \
  "$(rl_with '.repos[0].release.changesets.files |= .[1:2] | .repos[1].release.latest.commits |= map(select(.type == "fix"))')"

# issues.jq on one repository of a digest, with the given open issues.
rl_plan() {
  jq -c -n -L scripts --argjson d "$(jq -c --arg n "$2" '.repos[] | select(.name == $n)' <<<"$1")" --argjson issues "${3:-[]}" \
    'include "issues"; plan($d; $issues; {}; "2026-12-16"; "https://example.com/kogut")'
}
rl_issues='[{"number": 7, "title": "Release: 3 changesets wait for a version PR", "url": "u7", "key": "release:pending", "body": "old"}]'
rl_app_issues='[{"number": 8, "title": "Release: 3 changes merged since v1.2.0 are not released", "url": "u8", "key": "release:unreleased", "body": "old"}]'
check "the issue's facts give the changesets, their packages, and that merging the version PR is the owner's" \
  '.[] | select(.key == "release:pending") | .action == "open" and (.body
     | contains("- Changesets waiting for a version PR: 3, the oldest since 2026-12-08\n- Packages: `@example/reporter` minor, `@example/sdk` patch\n- Changesets whose frontmatter kogut could not read: 1\n- Nothing reaches npm until a version PR")
       and contains("kogut may prepare it through `/kogut fix <repo>`, and only the owner merges it."))' "$(rl_plan "$rl" pkgs)"
check "a release's facts give its tag, the commits since and the ones a release carries" \
  '.[] | select(.key == "release:unreleased") | .action == "open" and (.body
     | contains("- Latest release: [v1.2.0](https://github.com/example/app/releases/tag/v1.2.0), published on 2026-11-30\n- Commits on the default branch since: 6\n- Of those, the ones a release carries (`feat`, `fix`, `perf` or breaking): 3 (1 feat, 1 fix, 1 refactor, 1 breaking), the oldest merged on 2026-12-05\n- A release is the owner")
       and contains("only the owner tags and publishes it."))' "$(rl_plan "$rl" app)"
check "the issue stays open while a version PR is open and the changesets still wait" \
  '. == [{action: "keep", number: 7, title: "Release: 3 changesets wait for a version PR", url: "u7"}]' \
  "$(rl_plan "$(rl_with "$rl_pr open_pr(\"pkgs\"; pr(602; \"chore: version packages\"; \"x\"; \"example\"; false))")" pkgs "$rl_issues")"
check "and while the changesets could not be read" \
  '[.[].action] == ["keep"]' "$(rl_plan "$(rl_with '.repos[0].release = {status: "unavailable", changesets: null, latest: null}')" pkgs "$rl_issues")"
check "it closes once the changesets are released, and says so" \
  '. == [{action: "close", number: 7, title: "Release: 3 changesets wait for a version PR", url: "u7",
     comment: "On 2026-12-16 kogut no longer reports this: the changesets that waited for a version PR are released. Closing."}]' \
  "$(rl_plan "$(rl_with '.repos[0].release.changesets.files = []')" pkgs "$rl_issues")"
check "a release's issue closes once a release carries its changes, and stays open while the tag cannot be compared" \
  '[.[] | .[] | [.action, .comment]] == [["close", "On 2026-12-16 kogut no longer reports this: the changes that waited for a release are released. Closing."], ["keep", null]]' \
  "$(jq -cs . <<<"$(rl_plan "$(rl_with '.repos[1].release.latest |= (.ahead = 0 | .commits = [] | .compare = "identical")')" app "$rl_app_issues")
    $(rl_plan "$(rl_with '.repos[1].release.latest.compare = "diverged"')" app "$rl_app_issues")")"

rl_digest() { jq -c -f scripts/digest.jq <<<"$1"; }
# kogut's own version PR, with what kogut_pr reads. Set outside "$(...)", which
# bash 3.2 brace-expands.
rl_kogut_pr='pr(601; "chore: version packages"; "kogut/version-packages"; "app/kogut-agent"; false)
  + {headRefOid: "1111111111111111111111111111111111111111", commits: [], reviews: [], comments: [],
     new_releases: {lockfiles: [], count: 0, youngest: null, recent: [], unread: []}}'
check "the digest is yellow and names the changesets with their packages, and the changes since a release with a link to them" \
  '(.[] | select(.name == "pkgs") | .status == "yellow" and (.text | contains("**Release:** 3 changesets wait for a version PR, the oldest since 2026-12-08: `@example/reporter` minor, `@example/sdk` patch.")))
   and (.[] | select(.name == "app") | .status == "yellow" and (.text | contains("**Release:** 3 changes merged since [v1.2.0](https://github.com/example/app/compare/v1.2.0...main) are not released (1 feat, 1 fix, 1 refactor, 1 breaking), the oldest since 2026-12-05.")))
   and all(.[] | select(.name | IN("quiet", "never", "forked")); .status == "green" and (.text | contains("Release") | not))' \
  "$(rl_digest "$rl")"
check "a release PR of the owner's own waits for them, while a draft or one of kogut's own is not listed there" \
  '.[0] | .status == "yellow" and (.text | contains("**Release PRs waiting for you:** [#602](https://github.com/example/pkgs/pull/602)")
     and (contains("#601") or contains("#603") or contains("**Release:**") | not))' \
  "$(rl_digest "$(rl_with "$rl_pr open_pr(\"pkgs\"; pr(602; \"chore: version packages\"; \"x\"; \"example\"; false))
    | open_pr(\"pkgs\"; pr(603; \"Version Packages\"; \"changeset-release/main\"; \"example\"; true))
    | open_pr(\"pkgs\"; $rl_kogut_pr)")")"
check "a release that could not be read is said in the digest, and changes nothing" \
  '.[0] | .status == "green" and (.text | contains("**Release:** could not be read.") and contains("Nothing needs you."))' \
  "$(rl_digest "$(rl_with '.repos[0].release = {status: "unavailable", changesets: null, latest: null}')")"
check "the summary lists both under what waits for you, with links, and the owner's release PR beside them" \
  '.status == "yellow" and (.text | contains("**Waits for you**\n- pkgs [3 changesets](https://github.com/example/pkgs/tree/main/.changeset): waiting for a version PR since 2026-12-08\n- app [3 changes since v1.2.0](https://github.com/example/app/compare/v1.2.0...main): not released, the oldest since 2026-12-05\n"))
   and (.text | contains("- quiet [#606](https://github.com/example/pkgs/pull/606): a release PR, for you to review and merge"))' \
  "$(rl="$(rl_with "$rl_pr open_pr(\"quiet\"; pr(606; \"chore(release): v2.1.0\"; \"x\"; \"example\"; false))")"
    jq -c --argjson reports "$(rl_digest "$rl")" -f scripts/summary.jq <<<"$rl")"

# policy.release_ignore: ephemeral-k8s-test-envs is in maintenance mode and
# restful-booker-api-testing is a test suite nobody installs, so their releases
# are milestones nothing waits for.
rl_ignored="$(rl_with '.policy.release_ignore = ["pkgs", "app"]')"
rl_check "a repository release_ignore names is judged to wait for nothing, with changesets or with a release" \
  '[rel("pkgs", "app") | [.status, .mechanism, .judged, .waiting, .flagged]] == [["ignored", null, true, false, false], ["ignored", null, true, false, false]]
   and release_keys == []' "$rl_ignored"
rl_check "the others are judged as before" \
  'release_keys == ["app release:unreleased"] and rel("quiet").status == "ok"' "$(rl_with '.policy.release_ignore = ["pkgs"]')"
rl_check "a read that failed there says nothing either" \
  'rel("pkgs") | .status == "ignored" and .judged and (.flagged | not)' \
  "$(rl_with '.policy.release_ignore = ["pkgs"] | .repos[0].release = {status: "unavailable", changesets: null, latest: null}')"
check "its open release issue closes, and the comment says why" \
  '. == [{action: "close", number: 7, title: "Release: 3 changesets wait for a version PR", url: "u7",
     comment: "On 2026-12-16 kogut no longer reports this: `policy.release_ignore` names this repository, so kogut does not watch its releases. Closing."}]' \
  "$(rl_plan "$rl_ignored" pkgs "$rl_issues")"
check "and so does one whose release could not be read, or whose version PR is open" \
  '[.[] | .[] | .action] == ["close", "close"]' \
  "$(jq -cs . <<<"$(rl_plan "$(rl_with '.policy.release_ignore = ["pkgs"] | .repos[0].release = {status: "unavailable", changesets: null, latest: null}')" pkgs "$rl_issues")
    $(rl_plan "$(rl_with "$rl_pr open_pr(\"pkgs\"; pr(602; \"chore: version packages\"; \"x\"; \"example\"; false)) | .policy.release_ignore = [\"pkgs\"]")" pkgs "$rl_issues")")"
check "the digest says nothing of its releases, not even a failed read, and still lists a release PR the owner opened there" \
  '(.[0] | .status == "green" and (.text | contains("Release") | not))
   and (.[1] | .status == "yellow" and (.text | contains("**Release PRs waiting for you:** [#602](https://github.com/example/pkgs/pull/602)") and (contains("**Release:**") | not)))' \
  "$({ rl_digest "$(rl_with '.policy.release_ignore = ["pkgs"] | .repos[0].release = {status: "unavailable", changesets: null, latest: null}')"
       rl_digest "$(rl_with "$rl_pr open_pr(\"pkgs\"; pr(602; \"chore: version packages\"; \"x\"; \"example\"; false)) | .policy.release_ignore = [\"pkgs\"]")"; } | jq -cs 'map(.[0])')"

# collect.sh through the fake gh above: one call lists .changeset/ and the
# latest release, a second reads the changesets chosen.
check "collect.sh lists .changeset/ and the latest release in one call, and reads only the changesets it may in a second" \
  "$nc_calls"' (calls("latestRelease") | length) == 1 and (calls("history(path:") | length == 1 and (.[0]
     | contains("-f f0=main:.changeset/brave-owls-wait.md -f p0=.changeset/brave-owls-wait.md -f f1=main:.changeset/quiet-lions-sing.md -f p1=.changeset/quiet-lions-sing.md -f query=")
       and (contains("odd") or contains("huge") or contains("README") or contains("notes") or contains("config.json") | not)))' "$ra_owner"
check "it keeps each changeset's date and packages, each commit's date and type, and no other text, file names included" \
  '(.state.repos[0].release == {status: "ok",
     changesets: {status: "ok", skipped: 2, files: [
       {added_at: "2026-11-08T11:35:18Z", releases: [{package: "@example/reporter", bump: "minor"}, {package: "@example/sdk", bump: "patch"}]},
       {added_at: "2026-11-05T11:35:02Z", releases: null}]},
     latest: {tag: "v1.4.0", published_at: "2026-11-01T09:00:00Z", url: "https://github.com/example/flakemetry/releases/tag/v1.4.0",
       compare: "ahead", ahead: 4, commits: [{at: "2026-11-02T09:00:00Z", type: "feat", breaking: false},
         {at: "2026-11-03T09:00:00Z", type: "fix", breaking: true}, {at: "2026-11-04T09:00:00Z", type: "other", breaking: false},
         {at: null, type: "other", breaking: false}]}})
   and (.state | tojson | (contains("SENTINEL-HEADLINE") or contains("SENTINEL-CHANGESET") or contains("brave-owls") or contains("quiet-lions")) | not)' \
  "$ra_owner"
check "and the signals count what they could not read, and flag from the oldest they could" \
  '.repos[0].release | .mechanism == "changesets" and .count == 4 and .unread == 1 and .skipped == 2
     and .oldest_at == "2026-11-05T11:35:02Z" and (.judged | not) and .flagged' \
  "$(jq '.state' <<<"$ra_owner" | KOGUT_NOW=2026-11-12T12:00:00Z jq -f scripts/signals.jq)"
check "with read_as app the release is read with the App's read token too" \
  "$nc_calls"' (calls("latestRelease") + calls("history(path:")) | length == 2 and all(.[]; startswith("read-token "))' "$ra_app"
check "a listing that fails leaves the release unavailable, and reads no changeset" \
  "$nc_calls"' .state.repos[0].release == {status: "unavailable", changesets: null, latest: null} and calls("history(path:") == []' \
  "$(nc_collect 'del(.responses.release_list)')"
check "changesets that cannot be read leave them unavailable, and the release as read" \
  '.state.repos[0].release | .changesets == {status: "unavailable", files: [], skipped: 2} and .latest.tag == "v1.4.0"' \
  "$(nc_collect 'del(.responses.changeset_text)')"
check "without .changeset/config.json, or with no changeset waiting, there is no second call" \
  "$nc_calls"' .[0].state.repos[0].release.changesets == null and .[1].state.repos[0].release.changesets == {status: "ok", files: [], skipped: 0}
     and all(.[]; calls("history(path:") == [])' \
  "$({ nc_collect '.responses.release_list.data.repository.config = null'
       nc_collect '.responses.release_list.data.repository.changesets.entries |= map(select(.name | IN("README.md", "config.json")))'; } | jq -cs .)"
check "a repository that never released has no latest release, and a tag or link outside plain characters is not kept" \
  '[.[].state.repos[0].release.latest] | .[0] == null and (.[1] | .tag == null and .url == null and .ahead == 4)' \
  "$({ nc_collect '.responses.release_list.data.repository.latestRelease = null'
       nc_collect '.responses.release_list.data.repository.latestRelease |= (.tagName = "v1 <b>SENTINEL</b>" | .url = "javascript:alert(1)")'; } | jq -cs .)"

rm -rf "$ra_dir"

echo
echo "a kogut PR in conflict with its base"
# The fixture of the lockfile cooldown, with some of its PRs in conflict.
rf_signals() { jq "$1" "$lc_fixture" | KOGUT_NOW=2026-11-12T12:00:00Z jq -f scripts/signals.jq; }
rf_set='def mergeable($ns; $m): (.repos[] | select(.name == "locks") | .prs[] | select(.number | IN($ns[])) | .mergeable) = $m;'
rf="$(rf_signals "$rf_set mergeable([40, 41, 44, 46, 48]; \"CONFLICTING\")")"
lc_check "a PR in conflict needs a refresh, whatever its checks last said" \
  '[k(41, 40, 44, 46) | .needs] == ["refresh", "refresh", "refresh", "refresh"] and all(k(41, 40, 44, 46); .mergeable == "CONFLICTING")' "$rf"
lc_check "the owner's words still come first" 'k(48).needs == "answer"' "$rf"
lc_check "a PR that merges cleanly is judged as before" '[k(42, 43) | .needs] == ["review", "cooldown"]' "$rf"
lc_check "an answer GitHub has not worked out yet is not a conflict" 'k(41).needs == "review"' \
  "$(rf_signals "$rf_set mergeable([41]; \"UNKNOWN\")")"
lc_check "past the follow-up limit a conflict is the owner's, and without one the limit changes nothing" \
  '.[0] | k(41).needs == "owner" and k(42).needs == "review"' \
  "$(rf_signals "$rf_set mergeable([41]; \"CONFLICTING\") | .policy.followup_limit = 0" | jq -c '[.]')"
lc_check "the digest lists it as work for kogut, not as waiting for the owner" \
  '.[0].text | (capture("with work for kogut:\\*\\* (?<l>[^\n]*)").l | contains("#40") and contains("#41") and contains("#44"))
     and (capture("waiting for you:\\*\\* (?<l>[^\n]*)").l | contains("#42") and (contains("#41") or contains("#40") | not))
     and (contains("kogut PRs in cooldown:** [#40]") | not)' \
  "$(jq -c -f scripts/digest.jq <<<"$rf")"
lc_check "and the summary does not hand it to the owner" \
  '.text | split("**Waits for you**\n")[1] | split("\n**")[0] | contains("#42") and (contains("#41") or contains("#40") | not)' \
  "$(summary_of "$rf")"

# fix-start.sh --refresh and update-fix-pr.sh, against a repository of the test's
# own and a gh that keeps GitHub's side of it: PR #7 from kogut/vite into main,
# and the Git database API, which builds real objects in the test's origin. What
# was said on the PR is in the file said, and RF_COMPARE=fail fails a comparison.
rf_dir="$(mktemp -d)"
rf_git() { git -c user.name=test -c user.email=test@example.invalid -c init.defaultBranch=main -c commit.gpgsign=false "$@"; }
rf_o() { git --git-dir="$rf_dir/origin.git" "$@"; }
rf_git init -q --bare "$rf_dir/origin.git"
rf_git init -q "$rf_dir/clone"
(
  cd "$rf_dir/clone"
  rf_git remote add origin "$rf_dir/origin.git"
  rf_git symbolic-ref HEAD refs/heads/main
  printf 'one\ntwo\nthree\n' >app.txt
  printf 'lock: 1\n' >pnpm-lock.yaml
  printf 'notes\n' >notes.md
  rf_git add -A
  rf_git commit -qm "the base"
  rf_git push -q origin HEAD:refs/heads/main
  # The PR changes a line and the lockfile.
  rf_git checkout -q -b kogut/vite
  printf 'one\nTWO\nthree\n' >app.txt
  printf 'lock: 1\nvite: 8\n' >pnpm-lock.yaml
  rf_git commit -qam "build: move to vite 8"
  rf_git push -q origin HEAD:refs/heads/kogut/vite HEAD:refs/pull/7/head
  # main moves on: the same line, the lockfile, a file the PR leaves alone, and a workflow.
  rf_git checkout -q main
  mkdir -p .github/workflows
  printf 'one\n2\nthree\n' >app.txt
  printf 'lock: 2\n' >pnpm-lock.yaml
  printf 'notes, edited on main\n' >notes.md
  printf 'on: push\n' >.github/workflows/ci.yml
  rf_git add -A
  rf_git commit -qm "main moves on"
  rf_git push -q origin HEAD:refs/heads/main
) >/dev/null 2>&1
rf_pr="$(rf_o rev-parse refs/heads/kogut/vite)"
rf_base="$(rf_o rev-parse refs/heads/main)"
mkdir -p "$rf_dir/kogut/bin"
cp -R scripts "$rf_dir/kogut/"
jq --arg p "$rf_dir/clone" '(.repos[] | select(.name == "flakemetry") | .path) = $p' kogut.config.json >"$rf_dir/kogut/kogut.config.json"
cat >>"$rf_dir/kogut/scripts/lib.sh" <<'EOF'
kogut_app_token() { echo "app-token $2" >>"$RF_LOG"; echo test-token; }
kogut_scan() { cat >/dev/null; }
EOF
cat >"$rf_dir/kogut/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
g() { git --git-dir="$RF_ORIGIN" -c user.name=github -c user.email=github@example.invalid "$@"; }
echo "${GH_TOKEN:-no-token} $(tr '\n' ' ' <<<"$*")" >>"$RF_LOG"
filter="" method=GET path="" sha="" input=false prev=""
for arg in "$@"; do
  case "$prev" in
    --jq) filter="$arg" ;;
    -X) method="$arg" ;;
    -f) case "$arg" in sha=*) sha="${arg#sha=}" ;; esac ;;
  esac
  case "$arg" in repos/*) path="$arg" ;; --input) input=true ;; esac
  prev="$arg"
done
out() { if [ -n "$filter" ]; then jq -r "$filter" <<<"$1"; else printf '%s\n' "$1"; fi; }
if [ "$1" = pr ]; then
  head="$(g rev-parse refs/heads/kogut/vite)"
  # The PR's commits are the ones on its branch that main does not have.
  out "$(jq -n --arg h "$head" --argjson n "$(g rev-list --count --first-parent "refs/heads/main..$head")" --slurpfile said "$RF_SAID" \
    '{state: "OPEN", author: {login: "app/kogut-agent"}, headRefName: "kogut/vite", headRefOid: $h, baseRefName: "main",
      url: "https://github.test/flakemetry/pull/7", body: "", files: [],
      comments: ($said[0].comments // []), reviews: ($said[0].reviews // []),
      commits: [range($n) | {authors: [{login: "kogut-agent[bot]"}]}]}')"
  exit 0
fi
body=""
[ "$input" = false ] || body="$(cat)"
case "$method $path" in
  "GET repos/"*"/compare/"*)
    [ "${RF_COMPARE:-}" != fail ] || { echo '{"message": "Server Error"}'; echo "gh: Server Error (HTTP 502)" >&2; exit 1; }
    spec="${path##*/compare/}"
    base="${spec%%...*}" branch="${spec##*...}"
    if [ "$(g rev-parse "refs/heads/$branch")" = "$base" ]; then out '{"status": "identical"}'
    elif g merge-base --is-ancestor "$base" "refs/heads/$branch" 2>/dev/null; then out '{"status": "ahead"}'
    else out '{"status": "diverged"}'; fi ;;
  "POST repos/"*"/git/blobs")
    out "$(jq -n --arg s "$(jq -j '.content | @base64d' <<<"$body" | g hash-object -w --stdin)" '{sha: $s}')" ;;
  "POST repos/"*"/git/trees")
    index="$(mktemp -u)"
    GIT_INDEX_FILE="$index" g read-tree "$(jq -r '.base_tree' <<<"$body")"
    while IFS=$'\t' read -r mode blob file; do
      if [ "$blob" = null ]; then
        GIT_INDEX_FILE="$index" g update-index --force-remove "$file"
      else
        GIT_INDEX_FILE="$index" g update-index --add --cacheinfo "$mode,$blob,$file"
      fi
    done < <(jq -r '.tree[] | [.mode, (.sha // "null"), .path] | @tsv' <<<"$body")
    tree="$(GIT_INDEX_FILE="$index" g write-tree)"
    rm -f "$index"
    out "$(jq -n --arg s "$tree" '{sha: $s}')" ;;
  "POST repos/"*"/git/commits")
    parents=()
    while IFS= read -r p; do parents+=(-p "$p"); done < <(jq -r '.parents[]' <<<"$body")
    out "$(jq -n --arg s "$(g commit-tree "$(jq -r '.tree' <<<"$body")" "${parents[@]}" -m "$(jq -r '.message' <<<"$body")")" '{sha: $s}')" ;;
  "PATCH repos/"*"/git/refs/heads/kogut/vite")
    # force=false: the branch moves only as a fast forward.
    g merge-base --is-ancestor refs/heads/kogut/vite "$sha" || { echo "gh: Update is not a fast forward (HTTP 422)" >&2; exit 1; }
    g update-ref refs/heads/kogut/vite "$sha"
    g update-ref refs/pull/7/head "$sha" ;;
  "POST repos/"*"/issues/7/comments") jq -r '.body' <<<"$body" >"$RF_COMMENT" ;;
  *) echo "gh: unexpected $method $path" >&2; exit 1 ;;
esac
EOF
chmod +x "$rf_dir/kogut/bin/gh"
echo '{}' >"$rf_dir/said"
rf_run() { # the status and output of one call in the copy, as JSON
  local status=0 out
  out="$(env -u GH_TOKEN RF_ORIGIN="$rf_dir/origin.git" RF_LOG="$rf_dir/gh.log" RF_COMMENT="$rf_dir/comment" RF_SAID="$rf_dir/said" \
    KOGUT_HOLD_FILE=/nonexistent PATH="$rf_dir/kogut/bin:$PATH" "$rf_dir/kogut/scripts/$1" "${@:2}" 2>&1)" || status=$?
  jq -cn --argjson status "$status" --arg out "$out" '{$status, $out}'
}
rf_wt="$rf_dir/kogut/.kogut/fixes/flakemetry/vite"
check "a refresh merges the base into the worktree, takes its lockfile and names what is left" \
  '.status == 0 and (.out | contains("follows up: #7 at '"${rf_pr:0:7}"', branch kogut/vite")
     and contains("merged in: main at '"${rf_base:0:7}"', not committed")
     and contains("lockfile: pnpm-lock.yaml is now as on main; add what the fix needs with ./scripts/fix-lockfile.sh flakemetry vite\n")
     and contains("in conflict: app.txt (resolve it in the worktree)"))' \
  "$(rf_run fix-start.sh flakemetry --pr 7 --refresh)"
check "nothing is committed, and the marker pins the head and the commit of the base" \
  '.head == "'"$rf_pr"'" and .lock == "lock: 2" and .notes == "notes, edited on main"
     and .marker == {number: 7, head: "'"$rf_pr"'", owner_spoke: "", base: "'"$rf_base"'", base_branch: "main", conflicts: ["app.txt"], lockfiles: ["pnpm-lock.yaml"]}' \
  "$(jq -n --arg head "$(git -C "$rf_wt" rev-parse HEAD)" --arg lock "$(cat "$rf_wt/pnpm-lock.yaml")" \
    --arg notes "$(cat "$rf_wt/notes.md")" --slurpfile marker "$rf_wt.pr" '{$head, $lock, $notes, marker: $marker[0]}')"
printf 'build: merge main and write the lockfile again\n\nmain moved on, so this takes it in.\n' >"$rf_wt.md"
check "a conflict left as git wrote it is not pushed" \
  '.status != 0 and (.out | contains("app.txt still has conflict markers: resolve it first"))' \
  "$(rf_run update-fix-pr.sh flakemetry vite --dry-run)"
# Resolved: the PR's line stays, and the lockfile gets the fix's part again.
printf 'one\nTWO\nthree\n' >"$rf_wt/app.txt"
printf 'lock: 2\nvite: 8\n' >"$rf_wt/pnpm-lock.yaml"
check "a refresh is a commit, never only a comment" \
  '.status != 0 and (.out | contains("a refresh pushes a commit"))' "$(rf_run update-fix-pr.sh flakemetry vite --comment-only)"
# A commit with the base's files that is on another branch, not on main.
rf_other="$(rf_o -c user.name=test -c user.email=test@example.invalid commit-tree "$rf_base^{tree}" -p "$rf_base" -m "elsewhere")"
rf_o update-ref refs/heads/elsewhere "$rf_other"
git -C "$rf_dir/clone" fetch -q origin elsewhere
cp "$rf_wt.pr" "$rf_dir/marker"
jq --arg b "$rf_other" '.base = $b' "$rf_dir/marker" >"$rf_wt.pr"
rf_refused="$(rf_run update-fix-pr.sh flakemetry vite)"
check "a second parent that is not on the base branch is refused, and the branch stays" \
  '.status != 0 and (.out | contains("'"${rf_other:0:7}"' is not on main; start again")) and .branch == "'"$rf_pr"'"' \
  "$(jq -c --arg b "$(rf_o rev-parse refs/heads/kogut/vite)" '. + {branch: $b}' <<<"$rf_refused")"
cp "$rf_dir/marker" "$rf_wt.pr"
check "a comparison GitHub did not answer says so, and does not call the base a stranger" \
  '.status != 0 and (.out | contains("could not compare '"${rf_base:0:7}"' with main on GitHub: nothing was sent, try again")
     and (contains("is not on main") | not))' \
  "$(RF_COMPARE=fail rf_run update-fix-pr.sh flakemetry vite --dry-run)"
check "the owner is shown what the PR holds against the base, not what the base brought in" \
  '.status == 0 and (.out | contains("follow-up 1 of 3 on https://github.test/flakemetry/pull/7")
     and contains("refresh: a merge of main at '"${rf_base:0:7}"'; the files below are all the PR holds against it")
     and contains(" app.txt ") and contains(" pnpm-lock.yaml ") and contains("2 files changed")
     and (contains("notes.md") or contains("ci.yml") | not) and contains("not pushed: --dry-run"))' \
  "$(rf_run update-fix-pr.sh flakemetry vite --dry-run)"
check "a workflow the base brought in is not the fix's, so --workflows is refused" \
  '.status != 0 and (.out | contains("the fix changes no workflow: drop --workflows"))' \
  "$(rf_run update-fix-pr.sh flakemetry vite --workflows --dry-run)"
: >"$rf_dir/gh.log"
rf_pushed="$(rf_run update-fix-pr.sh flakemetry vite)"
rf_new="$(rf_o rev-parse refs/heads/kogut/vite)"
check "the push is a merge of the PR's head and the base, holding only the fix against it" \
  '.status == 0 and (.out | contains("follow-up 1 of 3, as kogut-agent[bot], merging main at '"${rf_base:0:7}"')"))
     and .parents == "'"$rf_new $rf_pr $rf_base"'" and .changed == "app.txt,pnpm-lock.yaml"
     and .app == "one\nTWO\nthree" and .lock == "lock: 2\nvite: 8" and .message == "build: merge main and write the lockfile again"' \
  "$(jq -c --arg parents "$(rf_o rev-list --parents -n 1 "$rf_new")" --arg changed "$(rf_o diff --name-only "$rf_base" "$rf_new" | paste -sd, -)" \
    --arg app "$(rf_o show "$rf_new:app.txt")" --arg lock "$(rf_o show "$rf_new:pnpm-lock.yaml")" \
    --arg message "$(rf_o log -1 --format=%s "$rf_new")" '. + {$parents, $changed, $app, $lock, $message}' <<<"$rf_pushed")"
check "every write went out as the App, the PR has the comment, and the worktree is gone" \
  '(.log | split("\n") | map(select(test(" -X (POST|PATCH) "))) | length >= 5 and all(startswith("test-token ")))
     and ([.log | split("\n")[] | select(contains("/git/blobs"))] | length) == 1
     and (.comment | contains("main moved on, so this takes it in.") and contains("follow-up 1 of 3), a merge of main at '"${rf_base:0:7}"'."))
     and .worktree == "gone"' \
  "$(jq -n --rawfile log "$rf_dir/gh.log" --rawfile comment "$rf_dir/comment" \
    --arg worktree "$([ -e "$rf_wt" ] && echo there || echo gone)" '{$log, $comment, $worktree}')"
check "the token may comment on the PR, which GitHub counts as a pull request write, not an issue one" \
  '[.log | split("\n")[] | select(startswith("app-token ")) | ltrimstr("app-token ") | fromjson]
     | length == 1 and .[0].pull_requests == "write" and .[0].contents == "write" and (.[0] | has("issues") | not)' \
  "$(jq -n --rawfile log "$rf_dir/gh.log" '{$log}')"
rf_again="$(rf_run fix-start.sh flakemetry --pr 7 --refresh)"
check "a PR that holds the base already has nothing to refresh, and no worktree is left" \
  '.status != 0 and (.out | contains("#7 already holds main at '"${rf_base:0:7}"': there is nothing to refresh")) and .worktree == "gone"' \
  "$(jq -c --arg w "$([ -e "$rf_wt" ] && echo there || echo gone)" '. + {worktree: $w}' <<<"$rf_again")"
# A plain follow-up is still one commit on top of the head. The owner asked for
# it before it starts, and what the owner writes after that stops it.
rf_owner="$(jq -r .owner kogut.config.json)"
rf_say() { # what is on the PR besides that request: a jq object with comments and reviews
  local more="${1:-}"
  [ -n "$more" ] || more='{}'
  jq -n --arg owner "$rf_owner" "($more)"' as $more
    | {comments: ([{author: {login: $owner}, createdAt: "2026-12-01T10:00:00Z", body: "add the fourth line"}] + ($more.comments // [])),
       reviews: ($more.reviews // [])}' >"$rf_dir/said"
}
rf_say
rf_run fix-start.sh flakemetry --pr 7 >/dev/null
check "a follow-up records when the owner last spoke, by GitHub's date" \
  '.owner_spoke == "2026-12-01T10:00:00Z"' "$(cat "$rf_wt.pr")"
printf 'one\nTWO\nthree\nfour\n' >"$rf_wt/app.txt"
printf 'fix: add the fourth line\n\nThe fourth line was missing.\n' >"$rf_wt.md"
check "what the owner had said by then is what it answers" \
  '.status == 0 and (.out | contains("not pushed: --dry-run"))' "$(rf_run update-fix-pr.sh flakemetry vite --dry-run)"
rf_stopped='.status != 0 and .branch == "'"$rf_new"'" and (.log | test(" -X (POST|PATCH) ") | not)
  and (.out | contains("Read it (./scripts/pr-feedback.sh flakemetry 7) and start again: ./scripts/fix-start.sh flakemetry vite --discard, then ./scripts/fix-start.sh flakemetry --pr 7"))'
rf_try() { # update-fix-pr.sh with these flags, then where the branch is and what gh was asked
  local got
  : >"$rf_dir/gh.log"
  got="$(rf_run update-fix-pr.sh flakemetry vite "$@")"
  jq -c --arg branch "$(rf_o rev-parse refs/heads/kogut/vite)" --rawfile log "$rf_dir/gh.log" '. + {$branch, $log}' <<<"$got"
}
rf_say '{comments: [{author: {login: $owner}, createdAt: "2026-12-01T10:05:00Z", body: "and a fifth"}]}'
for flags in '' '--dry-run'; do
  # shellcheck disable=SC2086 # no flag is no argument
  check "a comment the owner wrote after the start stops the push, and is named${flags:+: $flags}" \
    "$rf_stopped"' and (.out | contains("the owner wrote on #7 after this worktree started: a comment at 2026-12-01T10:05:00Z."))' \
    "$(rf_try $flags)"
done
rf_say '{reviews: [{author: {login: $owner}, submittedAt: "2026-12-01T10:06:00Z", state: "CHANGES_REQUESTED", body: ""}]}'
check "so does a review that asks for changes" \
  "$rf_stopped"' and (.out | contains("a review (CHANGES_REQUESTED) at 2026-12-01T10:06:00Z."))' "$(rf_try)"
printf 'one\nTWO\nthree\n' >"$rf_wt/app.txt"
for flags in '--comment-only' '--comment-only --dry-run'; do
  # shellcheck disable=SC2086 # the flags are split on purpose
  check "and neither goes past with only a comment: $flags" "$rf_stopped" "$(rf_try $flags)"
done
printf 'one\nTWO\nthree\nfour\n' >"$rf_wt/app.txt"
rf_say '{comments: [{author: {login: "somebody"}, createdAt: "2026-12-01T10:07:00Z", body: "nice"}],
  reviews: [{author: {login: $owner}, submittedAt: "2026-12-01T10:07:00Z", state: "APPROVED", body: ""},
    {author: {login: $owner}, submittedAt: null, state: "PENDING", body: "not sent yet"}]}'
check "an approval, a review not sent yet and somebody else's comment stop nothing" \
  '.status == 0 and (.out | contains("not pushed: --dry-run"))' "$(rf_try --dry-run)"
cp "$rf_wt.pr" "$rf_dir/marker"
jq 'del(.owner_spoke)' "$rf_dir/marker" >"$rf_wt.pr"
check "a worktree that does not say when the owner last spoke has to start again" \
  '.status != 0 and .log == "" and (.out | contains("fix flakemetry/vite does not say when the owner last spoke on #7")
     and contains("start again: ./scripts/fix-start.sh flakemetry vite --discard"))' "$(rf_try --dry-run)"
cp "$rf_dir/marker" "$rf_wt.pr"
rf_plain="$(rf_run update-fix-pr.sh flakemetry vite)"
check "a follow-up without a refresh is one commit on top of the head, measured from it" \
  '.status == 0 and (.out | contains("follow-up 2 of 3, as kogut-agent[bot])")) and .parents == .head + " '"$rf_new"'"
     and .changed == "app.txt"' \
  "$(jq -c --arg head "$(rf_o rev-parse refs/heads/kogut/vite)" --arg parents "$(rf_o rev-list --parents -n 1 refs/heads/kogut/vite)" \
    --arg changed "$(rf_o diff --name-only "$rf_new" refs/heads/kogut/vite | paste -sd, -)" '. + {$head, $parents, $changed}' <<<"$rf_plain")"
# main takes in all the PR holds, so a refresh would leave it empty.
rf_o update-ref refs/heads/main "$(rf_o -c user.name=test -c user.email=test@example.invalid \
  commit-tree "refs/heads/kogut/vite^{tree}" -p refs/heads/main -m "main takes the change")"
rf_run fix-start.sh flakemetry --pr 7 --refresh >/dev/null
printf 'chore: merge main\n\nmain moved on.\n' >"$rf_wt.md"
rf_empty="$(rf_run update-fix-pr.sh flakemetry vite)"
check "a refresh that would leave the PR empty is not pushed" \
  '.status != 0 and (.out | contains("nothing of #7 is left once main is merged in")) and .branch == .before' \
  "$(jq -c --arg branch "$(rf_o rev-parse refs/heads/kogut/vite)" --arg before "$(jq -r .head "$rf_wt.pr")" '. + {$branch, $before}' <<<"$rf_empty")"
# Both sides add the same two files in a directory whose name git would quote.
rf_run fix-start.sh flakemetry vite --discard >/dev/null
(
  cd "$rf_dir/clone"
  rf_git fetch -q origin
  for side in main kogut/vite; do
    rf_git checkout -q -B "$side" "origin/$side"
    mkdir "$accented"
    printf 'lock: %s\n' "$side" >"$accented/pnpm-lock.yaml"
    printf 'as on %s\n' "$side" >"$accented/notes.md"
    rf_git add -A
    rf_git commit -qm "notes on $side"
    rf_git push -q origin "HEAD:refs/heads/$side"
  done
  rf_git push -q origin HEAD:refs/pull/7/head
) >/dev/null 2>&1
check "a lockfile and a file in conflict are told apart by name there too" \
  '.status == 0 and (.out | contains("lockfile: '"$accented"'/pnpm-lock.yaml is now as on main")
     and contains("in conflict: '"$accented"'/notes.md (resolve it in the worktree)"))' \
  "$(rf_run fix-start.sh flakemetry --pr 7 --refresh)"
printf 'chore: merge main\n\nmain moved on.\n' >"$rf_wt.md"
check "and one left in conflict there is not pushed" \
  '.status != 0 and (.out | contains("'"$accented"'/notes.md still has conflict markers: resolve it first"))' \
  "$(rf_run update-fix-pr.sh flakemetry vite --dry-run)"
rm -rf "$rf_dir"

echo
echo "progress, reading as the App"
# progress.sh in a copy: the App is installed everywhere but on kogut's own
# repository, and gh answers nothing, which counts as nothing to report.
pg_dir="$(mktemp -d)"
mkdir "$pg_dir/bin"
cp -R scripts "$pg_dir/"
cat >>"$pg_dir/scripts/lib.sh" <<'EOF'
kogut_app_jwt() { echo test-jwt; }
kogut_app_missing() {
  [ -n "${PG_NOWHERE:-}" ] || [ "$1" = ai-agentic-workflow ] || return 1
  echo "the kogut App is not installed on $1"
}
kogut_app_read_token() {
  local r
  for r in "$@"; do [ "$r" != ai-agentic-workflow ] || die "the kogut App is not installed on $r"; done
  echo read-token
}
EOF
# shellcheck disable=SC2016 # the script expands these when it runs
printf '#!/usr/bin/env bash\necho "${GH_TOKEN:-no-token} $(tr "\\n" " " <<<"$*")" >>"$PG_LOG"\n' >"$pg_dir/bin/gh"
# Without PG_MERGED no search matches anything. It lists the days PRs merged on,
# and a search then answers as GitHub's does: everything it matched in issueCount,
# and no more than the first 1,000 of it in nodes.
cat >>"$pg_dir/bin/gh" <<'EOF'
case "$*" in *"search(query"*) ;; *) exit 0 ;; esac
jq -n --arg args "$*" --argjson days "${PG_MERGED:-[]}" '
  ($args | capture("merged:(?<from>[0-9-]{10})\\.\\.(?<to>[0-9-]{10})") // null) as $w
  | [if $w then $days[] | select(. >= $w.from and . <= $w.to) else empty end]
  | {data: {search: {issueCount: length, nodes: [.[0:1000][] | {__typename: "PullRequest", mergedAt: "\(.)T09:00:00Z",
      repository: {name: "flakemetry"}, author: {login: "dependabot"}, mergedBy: {login: "kogut-agent"}}]}}}' | jq -c "${!#}"
EOF
chmod +x "$pg_dir/bin/gh"
pg_run() { # pg_run <read_as> [argument ...]: {status, out, err, log}
  local as="$1" status=0
  shift
  jq --arg as "$as" '.policy.read_as = $as' kogut.config.json >"$pg_dir/kogut.config.json"
  : >"$pg_dir/gh.log"
  env -u GH_TOKEN PG_NOWHERE="${PG_NOWHERE:-}" PG_LOG="$pg_dir/gh.log" PATH="$pg_dir/bin:$PATH" \
    "$pg_dir/scripts/progress.sh" "$@" >"$pg_dir/out" 2>"$pg_dir/err" || status=$?
  jq -n --argjson status "$status" --rawfile out "$pg_dir/out" --rawfile err "$pg_dir/err" --rawfile log "$pg_dir/gh.log" \
    '{$status, $out, $err, log: ($log | split("\n") | map(select(. != "")))}'
}
pg_others="$(jq '.repos | length - 1' kogut.config.json)"
pg_app="$(pg_run app)"
check "a run over every repository leaves out the one without the App, and the report says so" \
  '.status == 0 and (.err | contains("ai-agentic-workflow: left out, the kogut App is not installed on ai-agentic-workflow"))
     and (.out | contains("Not counted: ai-agentic-workflow (the kogut App is not installed on ai-agentic-workflow). The figures above cover the other repositories only.")
       and (contains("| ai-agentic-workflow |") | not))
     and ([.out | scan("(?m)^\\| [a-z0-9-]+ \\|")] | length) == '"$pg_others" "$pg_app"
check "every read carries the App's token, and none asks about that repository" \
  '.log | length > 0 and all(startswith("read-token ")) and all(contains("/ai-agentic-workflow/") | not)' "$pg_app"
check "the figures name what was left out" \
  '.status == 0 and (.out | fromjson | .left_out == [{name: "ai-agentic-workflow", why: "the kogut App is not installed on ai-agentic-workflow"}]
     and (.repos | length) == '"$pg_others"' and all(.repos[]; .name != "ai-agentic-workflow"))' "$(pg_run app --json)"
check "a repository the owner names still stops the run, before anything is read" \
  '.status != 0 and (.err | contains("the kogut App is not installed on ai-agentic-workflow")) and .log == [] and .out == ""' \
  "$(pg_run app ai-agentic-workflow)"
check "with the App installed nowhere there is nothing to read" \
  '.status != 0 and (.err | contains("the kogut App is installed on no watched repository")) and .log == []' \
  "$(PG_NOWHERE=1 pg_run app)"
check "reading as the owner counts every repository, as before" \
  '.status == 0 and .err == "" and (.out | contains("| ai-agentic-workflow |") and (contains("Not counted") | not))
     and (.log | length > 0 and all(startswith("no-token ")))
     and ([.out | scan("(?m)^\\| [a-z0-9-]+ \\|")] | length) == '"$pg_others"' + 1' "$(pg_run owner)"
# 2,500 merges over 25 days, 100 a day: more than one search returns.
pg_many="$(PG_MERGED="$(jq -nc '[range(1; 26) as $d | range(100) | "2026-10-\(if $d < 10 then "0" else "" end)\($d)"]')" \
  pg_run owner --json --since 2026-10-01)"
check "a window with more merges than a search returns is split, and each merge counts once" \
  '.status == 0 and (.out | fromjson | .totals.kogut.merged == 2500)' "$pg_many"
check "a day with more merges than a search returns fails the run instead of counting short" \
  '.status != 0 and .out == "" and (.err | contains("matched 1001 results") and contains("the search for merged PRs failed"))' \
  "$(PG_MERGED="$(jq -nc '[range(1001) | "2026-10-05"]')" pg_run owner --json --since 2026-10-01)"
rm -rf "$pg_dir"

echo
echo "local clones"
# A kogut clone of the test's own with a worktree elsewhere, and a config of its
# own, so the answers depend on neither this clone nor this machine.
lc_dir="$(cd "$(mktemp -d)" && pwd -P)"
git -c init.defaultBranch=main init -q "$lc_dir/base/kogut"
git -C "$lc_dir/base/kogut" -c user.name=kogut -c user.email=kogut@example.invalid commit -q --allow-empty -m init
git -C "$lc_dir/base/kogut" worktree add -q --detach "$lc_dir/elsewhere/wt"
mkdir -p "$lc_dir/plain"
jq -n '{repos: [{name: "self", path: "."}, {name: "sibling", path: "../sibling"}, {name: "dotted", path: "./../sibling"},
  {name: "up", path: "../../up"}, {name: "home", path: "~/clones/x"}, {name: "absolute", path: "/srv/clones/x"}]}' >"$lc_dir/config.json"
clones_of() { bash -c 'source scripts/lib.sh; KOGUT_ROOT="$1"; KOGUT_CONFIG="$2"; shift 2; for r; do kogut_repo_path "$r"; done' _ "$1" "$lc_dir/config.json" self sibling dotted up home absolute | jq -Rs 'split("\n")[:-1]'; }
check "a relative path is next to kogut's clone, and ~ and / paths are as written" \
  '. == ["'"$lc_dir"'/base/kogut", "'"$lc_dir"'/base/sibling", "'"$lc_dir"'/base/sibling", "'"$lc_dir"'/up", "'"$HOME"'/clones/x", "/srv/clones/x"]' \
  "$(clones_of "$lc_dir/base/kogut")"
check "from a worktree, a relative path is still next to the main working copy" \
  '. == ["'"$lc_dir"'/base/kogut", "'"$lc_dir"'/base/sibling", "'"$lc_dir"'/base/sibling", "'"$lc_dir"'/up", "'"$HOME"'/clones/x", "/srv/clones/x"]' \
  "$(clones_of "$lc_dir/elsewhere/wt")"
check "outside git, a relative path is next to kogut's own folder" \
  '.[0:2] == ["'"$lc_dir"'/plain", "'"$lc_dir"'/sibling"]' "$(clones_of "$lc_dir/plain")"
check "every watched repository's clone is given relative to kogut's own" \
  'all(.repos[]; .path == "." or (.path | test("^\\.\\./[a-z0-9-]+$")))' "$(cat kogut.config.json)"
rm -rf "$lc_dir"

home_dir="$(cd "$(mktemp -d)" && pwd -P)"
git -c init.defaultBranch=main init -q "$home_dir/main"
cp -R scripts kogut.config.json .gitignore "$home_dir/main/"
git -C "$home_dir/main" add -A
git -C "$home_dir/main" -c user.name=kogut -c user.email=kogut@example.invalid commit -q -m init
git -C "$home_dir/main" worktree add -q --detach "$home_dir/main/.claude/worktrees/wt"
wt_dir="$home_dir/main/.claude/worktrees/wt"
home_of() { bash -c 'source "$1/scripts/lib.sh"; echo "$KOGUT_HOME"' _ "$1"; }
check "run state and .env are the main working copy's, from it and from a worktree" \
  '. == ["'"$home_dir"'/main", "'"$home_dir"'/main"]' \
  "$(jq -n --arg a "$(home_of "$home_dir/main")" --arg b "$(home_of "$wt_dir")" '[$a, $b]')"
mkdir -p "$home_dir/main/.kogut/fixes/flakemetry/a-fix"
check "so a fix started in one blocks a second one from the other" '. == "a-fix\n"' \
  "$(bash -c 'source "$1/scripts/lib.sh"; kogut_fix_worktrees flakemetry' _ "$wt_dir" | jq -Rs .)"
printf 'DISCORD_WEBHOOK_FLAKEMETRY=x\n' >"$home_dir/main/.env"
printf 'DISCORD_WEBHOOK_RESTFUL_BOOKER_API_TESTING=y\n' >"$wt_dir/.env"
check "and notify.sh reads only the main working copy's .env, never one in the worktree" '. == "flakemetry\n"' \
  "$(bash -c 'cd "$1" && ./scripts/notify.sh --channels 2>&1' _ "$wt_dir" | jq -Rs .)"
rm "$wt_dir/.env"
# Nothing but the scripts above ran in this worktree, so the link is lib.sh's own.
link_of() { # sourcing lib.sh in a worktree: its status, what it says and what .kogut is there
  local status=0 out link="$1/.kogut" is=missing
  out="$(home_of "$1" 2>&1)" || status=$?
  if [ -L "$link" ]; then is="a link to $(readlink "$link")"; elif [ -e "$link" ]; then is="left as it was"; fi
  jq -cn --argjson status "$status" --arg out "$out" --arg is "$is" '{$status, $out, $is}'
}
check "a worktree gets its link to .kogut from the first script that runs there, with nothing to say" \
  '. == {status: 0, out: "'"$home_dir"'/main", is: "a link to '"$home_dir"'/main/.kogut"}' "$(link_of "$wt_dir")"
check "and a later one puts no second link inside it" '. == ["fixes"]' \
  "$(find "$home_dir/main/.kogut" -mindepth 1 -maxdepth 1 -exec basename {} \; | jq -R . | jq -s .)"
check "the link to .kogut in a worktree, and the worktree itself, stay out of git" '. == ""' \
  "$({ git -C "$wt_dir" status --porcelain; git -C "$home_dir/main" status --porcelain; } | jq -Rs .)"
check "the main working copy's own .kogut is no link" '.status == 0 and .is == "left as it was"' "$(link_of "$home_dir/main")"
git -C "$home_dir/main" worktree add -q --detach "$home_dir/main/.kogut/fixes/ai-agentic-workflow/a-fix"
check "a fix of this repository is a worktree of it too, and gets none" \
  '.status == 0 and .is == "missing" and .out == "'"$home_dir"'/main"' \
  "$(link_of "$home_dir/main/.kogut/fixes/ai-agentic-workflow/a-fix")"
git -C "$home_dir/main" worktree add -q --detach "$home_dir/main/.claude/worktrees/real"
mkdir "$home_dir/main/.claude/worktrees/real/.kogut"
check "a directory that is there already stays, with a warning that the scripts look elsewhere" \
  '.status == 0 and .is == "left as it was"
   and (.out | contains("kogut: warning: '"$home_dir"'/main/.claude/worktrees/real/.kogut is not a link to '"$home_dir"'/main/.kogut, which the scripts use"))' \
  "$(link_of "$home_dir/main/.claude/worktrees/real")"
git -C "$home_dir/main" worktree add -q --detach "$home_dir/main/.claude/worktrees/stuck"
mkdir "$home_dir/bin"
printf '#!/usr/bin/env bash\nexit 1\n' >"$home_dir/bin/ln"
chmod +x "$home_dir/bin/ln"
check "a link that cannot be made is a warning, and the script goes on" \
  '.status == 0 and .is == "missing" and (.out | contains("kogut: warning: could not link") and endswith("/main"))' \
  "$(PATH="$home_dir/bin:$PATH" link_of "$home_dir/main/.claude/worktrees/stuck")"
rm -rf "$home_dir"
check "every Claude worktree links .kogut, so the model and the scripts use one place" \
  '.worktree.symlinkDirectories == [".kogut"]' "$(cat .claude/settings.json)"
check "the model may read neither this .env nor, from a worktree, the main working copy's" \
  '.permissions.deny | index("Read(./.env)") != null and index("Read(~/**/ai-agentic-workflow/.env)") != null' "$(cat .claude/settings.json)"

echo
echo "agents in parallel"
diff_dir="$(mktemp -d)"
cp -R scripts kogut.config.json "$diff_dir/"
wt="$diff_dir/.kogut/fixes/flakemetry/a-fix"
mkdir -p "$wt"
git -C "$wt" init -q
printf 'one\n' >"$wt/kept.txt"
printf 'old\n' >"$wt/changed.txt"
git -C "$wt" add -A
git -C "$wt" -c user.name=t -c user.email=t@example.com commit -q -m base
first="$(git -C "$wt" rev-parse HEAD)"
printf 'base\n' >"$wt/from-base.txt"
git -C "$wt" add -A
git -C "$wt" -c user.name=t -c user.email=t@example.com commit -q -m second
printf 'new\n' >"$wt/changed.txt"
printf 'added\n' >"$wt/new.txt"
fix_diff() { "$diff_dir/scripts/fix-diff.sh" "$@" 2>&1 | jq -Rs .; }
before="$(git -C "$wt" status --porcelain; git -C "$wt" diff --cached --name-only)"
check "a fix's diff shows what changed and what is new, and nothing else" \
  'contains("-old") and contains("+new") and contains("+added") and contains("new.txt")
     and (contains("kept.txt") | not) and (contains("from-base.txt") | not)' "$(fix_diff flakemetry a-fix)"
after="$(git -C "$wt" status --porcelain; git -C "$wt" diff --cached --name-only)"
check "and leaves the worktree and its index as they were" '.[0] == .[1] and (.[0] | contains("?? new.txt"))' \
  "$(jq -n --arg a "$before" --arg b "$after" '[$a, $b]')"
printf '{"number": 1, "head": "x", "base": "%s", "base_branch": "main"}' "$first" >"$wt.pr"
check "after a refresh it is measured from the base that was merged in" 'contains("+base") and contains("from-base.txt")' \
  "$(fix_diff flakemetry a-fix)"
printf '{"number": 1, "head": "x", "base": "main", "base_branch": "main"}' >"$wt.pr"
check "a refresh that names no commit is refused" 'contains("names no commit of a base branch")' "$(fix_diff flakemetry a-fix)"
check "a slug that is not one is refused" 'contains("not a fix slug: ../a-fix")' "$(fix_diff flakemetry ../a-fix)"
check "so is a fix that does not exist" 'contains("there is no fix flakemetry/other-fix")' "$(fix_diff flakemetry other-fix)"
check "and a repository kogut does not watch" 'contains("is not in kogut.config.json")' "$(fix_diff elsewhere a-fix)"
rm -rf "$diff_dir"

front() { awk 'NR == 1 && /^---$/ { on = 1; next } on && /^---$/ { exit } on' "$1" | jq -Rs .; }
for agent in .claude/agents/*.md; do
  check "$(basename "$agent" .md) runs with dontAsk, so it never asks" 'test("(?m)^permissionMode: dontAsk$")' "$(front "$agent")"
done
for agent in kogut-reviewer kogut-upgrade-reviewer kogut-ci-doctor kogut-scout; do
  check "$agent has no tool that edits" '(capture("(?m)^tools: (?<t>.*)$").t | test("Edit|Write|NotebookEdit") | not)' \
    "$(front ".claude/agents/$agent.md")"
done
agents="$(find .claude/agents -name '*.md' -exec basename {} .md \; | jq -Rsc 'split("\n") | map(select(. != "")) | sort')"
check "the workflow starts every agent defined next to it, and no other" \
  '([.w | scan("agentType: .([a-z-]+).") | .[0]] | unique) == .a and (.a | length) == 5' \
  "$(jq -n --rawfile w .claude/workflows/kogut-agents.js --argjson a "$agents" '{w: $w, a: $a}')"
check "the workflow is the one the skill names" '.[0] | test("name: .kogut-agents.")' \
  "$(jq -n --rawfile w .claude/workflows/kogut-agents.js '[$w]')"

echo
echo "the README"
scripts="$(find scripts -type f -exec basename {} \; | jq -Rsc 'split("\n") | map(select(. != "")) | sort')"
check "the README links every script, and no script that is gone" \
  '([.r | scan("\\(scripts/([A-Za-z0-9._-]+)\\)") | .[0]] | unique) == .s' \
  "$(jq -n --rawfile r README.md --argjson s "$scripts" '{r: $r, s: $s}')"

echo
echo "App tokens"
# lib.sh's own kogut_app_token, with the JWT and curl faked: what it asks GitHub
# for, and what it refuses before asking.
at_dir="$(mktemp -d)"
mkdir "$at_dir/bin"
cat >"$at_dir/bin/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$AT_LOG"
case "$*" in
  *access_tokens*) echo '{"token": "test-token"}' ;;
  *) echo '{"id": 1}' ;;
esac
EOF
chmod +x "$at_dir/bin/curl"
at_run() {
  local out status
  : >"$at_dir/log"
  set +e
  out="$(AT_LOG="$at_dir/log" PATH="$at_dir/bin:$PATH" \
    bash -c 'source scripts/lib.sh; kogut_app_jwt() { echo test-jwt; }; kogut_app_token "$@"' _ "$@" 2>"$at_dir/err")"
  status=$?
  set -e
  jq -n --arg out "$out" --rawfile err "$at_dir/err" --rawfile log "$at_dir/log" --argjson status "$status" \
    '{status: $status, out: $out, err: $err, log: $log}'
}
check "a token that names no permissions is refused before GitHub is asked" \
  '.status != 0 and (.err | contains("needs the permissions")) and .log == ""' "$(at_run flakemetry)"
check "a permission is read or write, nothing else" \
  '.status != 0 and .log == ""' "$(at_run flakemetry '{"contents":"admin"}')"
check "a token carries the permissions named, for one repository" \
  '.status == 0 and .out == "test-token"
     and (.log | contains("{\"repositories\":[\"flakemetry\"],\"permissions\":{\"issues\":\"write\"}}"))' \
  "$(at_run flakemetry '{"issues":"write"}')"
echo 'not a key' >"$at_dir/not-a-key"
check "a key openssl cannot sign with stops there, rather than give a token without a signature" \
  'contains("openssl could not sign") and (contains("went on") | not)' \
  "$(KOGUT_APP_KEY="$at_dir/not-a-key" bash -c 'set -euo pipefail
    source scripts/lib.sh; jwt="$(kogut_app_jwt)" || exit 1; echo "went on: ${#jwt}"' 2>&1 | jq -Rs .)"
check "every script names the permissions its token needs" \
  '. == ""' "$({ grep -nE 'kogut_app_token "\$[a-z_]+"[[:space:]]*(2>[^)]*)?\)' scripts/*.sh || true; } | jq -Rs .)"
rm -rf "$at_dir"

echo
echo "the Node a lockfile fix runs on"
# Fake installs: nvm's under NVM_DIR, and a node first on PATH. Each node only
# prints its version, and gh and jq are linked in for lib.sh to load.
nb_dir="$(mktemp -d)"
mkdir -p "$nb_dir/path"
for v in 22.22.0 26.13.0 26.14.0; do
  mkdir -p "$nb_dir/nvm/versions/node/v$v/bin"
  printf '#!/bin/sh\necho v%s\n' "$v" >"$nb_dir/nvm/versions/node/v$v/bin/node"
  : >"$nb_dir/nvm/versions/node/v$v/bin/npm"
done
mkdir -p "$nb_dir/nvm/versions/node/v26.15.0/bin"
printf '#!/bin/sh\necho v26.15.0\n' >"$nb_dir/nvm/versions/node/v26.15.0/bin/node"
printf '#!/bin/sh\necho v25.6.1\n' >"$nb_dir/path/node"
: >"$nb_dir/path/npm"
chmod +x "$nb_dir"/nvm/versions/node/*/bin/* "$nb_dir"/path/*
ln -s "$(command -v gh)" "$nb_dir/path/gh"
ln -s "$(command -v jq)" "$nb_dir/path/jq"
# A repository: a pin at its root behind a comment and CRLF endings, none in
# appium-tests, its own in sub/, both files in both/, and a tree without one.
mkdir -p "$nb_dir/repo/appium-tests" "$nb_dir/repo/sub/deep" "$nb_dir/repo/both" "$nb_dir/bare/project"
printf '# CI reads this\r\nv26.14.0\r\n' >"$nb_dir/repo/.nvmrc"
printf '24\n' >"$nb_dir/repo/sub/.node-version"
printf '22\n' >"$nb_dir/repo/both/.nvmrc"
printf '24\n' >"$nb_dir/repo/both/.node-version"
nb_run() {
  local out status
  set +e
  out="$(cd "$nb_dir" && NVM_DIR="$nb_dir/nvm" PATH="$nb_dir/path:/usr/bin:/bin" \
    bash -c 'source "$0/scripts/lib.sh"; "$@"' "$OLDPWD" "$@" 2>/dev/null)"
  status=$?
  set -e
  jq -n --arg out "$out" --argjson status "$status" --arg dir "$nb_dir" '{status: $status, out: $out, dir: $dir}'
}
check "a major pin takes the newest release of its line installed" \
  '.status == 0 and .out == "\(.dir)/nvm/versions/node/v26.14.0/bin"' "$(nb_run kogut_node_bin 26)"
check "a pin to a minor or to a release takes only that, with or without a v" \
  '.[0].out == "\(.[0].dir)/nvm/versions/node/v26.13.0/bin" and .[1].out == "\(.[1].dir)/nvm/versions/node/v26.14.0/bin"' \
  "$(jq -s . <<<"$(nb_run kogut_node_bin 26.13)$(nb_run kogut_node_bin v26.14.0)")"
check "a pin matches whole numbers, so 26.1 is not 26.13 and 2 is not 22" \
  'map(.status) == [1, 1]' "$(jq -s . <<<"$(nb_run kogut_node_bin 26.1)$(nb_run kogut_node_bin 2)")"
check "an install without npm does not count" \
  '.status == 1 and .out == ""' "$(nb_run kogut_node_bin 26.15)"
check "the node on PATH counts as an install" \
  '.status == 0 and .out == "\(.dir)/path"' "$(nb_run kogut_node_bin 25)"
check "a pin nothing installed matches fails, and nothing is installed" \
  '.status == 1 and .out == ""' "$(nb_run kogut_node_bin 24)"
check "a pin that names no version is refused apart" \
  'map(.status) == [2, 2, 2]' \
  "$(jq -s . <<<"$(nb_run kogut_node_bin 'lts/*')$(nb_run kogut_node_bin node)$(nb_run kogut_node_bin '')")"
check "a project without a pin of its own takes the root's, read past comments and CRLF" \
  '.status == 0 and .out == ".nvmrc\tv26.14.0"' "$(nb_run kogut_node_pin repo/appium-tests repo)"
check "the pin nearest the project wins, from any depth below it" \
  '.status == 0 and .out == "sub/.node-version\t24"' "$(nb_run kogut_node_pin repo/sub/deep repo)"
check ".nvmrc comes before .node-version in one directory" \
  '.out == "both/.nvmrc\t22"' "$(nb_run kogut_node_pin repo/both repo)"
check "a tree without a pin prints nothing and succeeds" \
  '.status == 0 and .out == ""' "$(nb_run kogut_node_pin bare/project bare)"
check "a pin above the root is not read" \
  '.status == 0 and .out == ""' "$(nb_run kogut_node_pin repo/appium-tests repo/appium-tests)"
rm -rf "$nb_dir"

echo
echo "lockfile lines, for repo.sh grep --lockfiles"
lock_lines() { # a path, the matched line numbers, then the file's text; the status and output, as JSON
  local status=0 out
  out="$({ tr ' ' '\n' <<<"$2"; echo --; printf '%s\n' "$3"; } | awk -v path="$1" -f scripts/lockfile-lines.awk 2>&1)" || status=$?
  jq -cn --argjson status "$status" --arg out "$out" '{$status, $out}'
}
ll_pnpm="lockfileVersion: '9.0'

overrides:
  css-what@>=2.0.0 <8.1.0: ^8.1.0

importers:

  .:
    devDependencies:
      cheerio:
        specifier: ^1.1.2

  examples/public-demo:
    dependencies:
      cheerio:
        specifier: ^1.1.2
        version: 1.2.0

packages:

  '@babel/core@7.29.0':
    resolution: {integrity: sha512-x}

snapshots:

  cheerio-select@2.1.0:
    dependencies:
      css-what: 8.1.0

  css-what@8.1.0: {}"
check "pnpm: each line names its package, importer or section, and an entry's own line none" \
  '.status == 0 and (.out | split("\n")) == [
     "pnpm-lock.yaml:1:lockfileVersion: '"'"'9.0'"'"'",
     "pnpm-lock.yaml:4:css-what@>=2.0.0 <8.1.0: ^8.1.0 (in overrides)",
     "pnpm-lock.yaml:10:cheerio: (in the root project)",
     "pnpm-lock.yaml:15:cheerio: (in examples/public-demo)",
     "pnpm-lock.yaml:21:'"'"'@babel/core@7.29.0'"'"':",
     "pnpm-lock.yaml:22:resolution: {integrity: sha512-x} (in @babel/core@7.29.0)",
     "pnpm-lock.yaml:28:css-what: 8.1.0 (in cheerio-select@2.1.0)",
     "pnpm-lock.yaml:30:css-what@8.1.0: {}"]' \
  "$(lock_lines pnpm-lock.yaml "1 4 10 15 21 22 28 30" "$ll_pnpm")"
ll_npm='{
  "name": "demo",
  "lockfileVersion": 3,
  "packages": {
    "": {
      "name": "demo",
      "devDependencies": {
        "cheerio": "^1.1.2"
      }
    },
    "node_modules/cheerio-select": {
      "version": "2.1.0",
      "dependencies": {
        "css-what": "^6.1.0"
      }
    }
  }
}'
check "npm: a line under packages names its node_modules path, or the root project" \
  '.status == 0 and (.out | split("\n")) == [
     "app/npm-shrinkwrap.json:2:\"name\": \"demo\",",
     "app/npm-shrinkwrap.json:6:\"name\": \"demo\", (in the root project)",
     "app/npm-shrinkwrap.json:8:\"cheerio\": \"^1.1.2\" (in the root project)",
     "app/npm-shrinkwrap.json:11:\"node_modules/cheerio-select\": {",
     "app/npm-shrinkwrap.json:14:\"css-what\": \"^6.1.0\" (in node_modules/cheerio-select)"]' \
  "$(lock_lines app/npm-shrinkwrap.json "2 6 8 11 14" "$ll_npm")"
ll_yarn='# yarn lockfile v1


"@babel/core@^7.0.0", "@babel/core@^7.1.0":
  version "7.29.0"

cheerio-select@^2.1.0:
  version "2.1.0"
  dependencies:
    css-what "^6.1.0"

"css-what@^6.1.0":
  version "6.2.2"'
check "yarn: a line names the key above it, unquoted when it is one" \
  '.status == 0 and (.out | split("\n")) == [
     "yarn.lock:1:# yarn lockfile v1",
     "yarn.lock:5:version \"7.29.0\" (in \"@babel/core@^7.0.0\", \"@babel/core@^7.1.0\")",
     "yarn.lock:10:css-what \"^6.1.0\" (in cheerio-select@^2.1.0)",
     "yarn.lock:13:version \"6.2.2\" (in css-what@^6.1.0)"]' \
  "$(lock_lines yarn.lock "1 5 10 13" "$ll_yarn")"
check "a file that is not a lockfile is refused" \
  '.status == 1 and (.out | test("not a lockfile: package.json"))' \
  "$(lock_lines package.json "1" '{}')"

echo
echo "package manager configuration in a lockfile fix"
# A copy of the scripts outside any git repository is its own KOGUT_HOME, so the
# fixes live under it. Only refusals are run: past the check, npm would run.
fl_dir="$(mktemp -d)"
cp -R scripts kogut.config.json "$fl_dir/"
fl_start() { # a fix worktree with one commit
  local w="$fl_dir/.kogut/fixes/restful-booker-api-testing/$1"
  mkdir -p "$w"
  git -C "$w" init -q
  echo '{}' >"$w/package.json"
  echo 'nodeLinker: node-modules' >"$w/.yarnrc.yml"
  git -C "$w" add package.json .yarnrc.yml
  git -C "$w" -c user.name=t -c user.email=t@example.com commit -q -m base
}
fl_run() { # a fix's slug; the status and output of fix-lockfile.sh, as JSON
  local out status=0
  out="$("$fl_dir/scripts/fix-lockfile.sh" restful-booker-api-testing "$1" 2>&1)" || status=$?
  jq -cn --argjson status "$status" --arg out "$out" '{$status, $out}'
}
# An untracked .npmrc listed first, with more than a pipe buffer of names after
# it: grep -q at the end of a pipe could stop reading there and lose the match.
fl_start npmrc
fl_many="$fl_dir/.kogut/fixes/restful-booker-api-testing/npmrc/many"
mkdir -p "$fl_many"
for i in $(seq 1 2500); do : >"$fl_many/an-untracked-file-with-a-long-enough-name-$i.txt"; done
: >"$fl_dir/.kogut/fixes/restful-booker-api-testing/npmrc/.npmrc"
check "an untracked .npmrc is refused, however many files come after it" \
  '.status == 1 and (.out | test("refusing to run it"))' "$(fl_run npmrc)"
fl_start yarnrc
echo 'nodeLinker: pnp' >"$fl_dir/.kogut/fixes/restful-booker-api-testing/yarnrc/.yarnrc.yml"
check "a changed .yarnrc.yml is refused" \
  '.status == 1 and (.out | test("refusing to run it"))' "$(fl_run yarnrc)"
# No diff shows an ignored file, but npm reads it like any other.
fl_start ignored
echo '.npmrc' >"$fl_dir/.kogut/fixes/restful-booker-api-testing/ignored/.gitignore"
: >"$fl_dir/.kogut/fixes/restful-booker-api-testing/ignored/.npmrc"
check "an .npmrc that .gitignore names is refused too" \
  '.status == 1 and (.out | test("refusing to run it"))' "$(fl_run ignored)"
fl_start accented
mkdir "$fl_dir/.kogut/fixes/restful-booker-api-testing/accented/$accented"
: >"$fl_dir/.kogut/fixes/restful-booker-api-testing/accented/$accented/.pnpmfile.cjs"
check "so is a pnpmfile in a directory whose name git would quote" \
  '.status == 1 and (.out | test("refusing to run it"))' "$(fl_run accented)"
fl_start upper
: >"$fl_dir/.kogut/fixes/restful-booker-api-testing/upper/.NPMRC"
check "and an .npmrc in another case, which macOS opens all the same" \
  '.status == 1 and (.out | test("refusing to run it"))' "$(fl_run upper)"
rm -rf "$fl_dir"

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
