#!/usr/bin/env bash
# Collects the maintenance state of the repositories in kogut.config.json.
#
#   ./scripts/collect.sh [repo ...]
#
# Writes the raw snapshot to .kogut/state.json, or to $KOGUT_STATE when set, and
# prints the signals digest computed from it by signals.jq: per repository, only
# what needs attention. The digest is compact JSON, so it fits in one read; pipe
# it to jq to browse.
# Read-only — nothing on GitHub is changed. Besides GitHub it reads only the npm
# registry, for the dates of the releases kogut's and Dependabot's PRs newly
# lock.
#
# It reads with the owner's gh login, or with policy.read_as "app" with a
# read-only token of the App per repository. What that token may not read is
# recorded as unreadable, the same as a failed read, and never read as the owner.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

owner="$(kogut_owner)"
window="$(kogut_policy run_window)"
kogut_read_as >/dev/null

repos=()
if [ $# -gt 0 ]; then
  for r in "$@"; do
    kogut_require_repo "$r"
    repos+=("$r")
  done
else
  while IFS= read -r r; do repos+=("$r"); done < <(kogut_repos)
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# Why the latest run of a red workflow failed, as {kind, signature}. A finished
# run's text never changes, so the answer is kept per run attempt and per version
# of the table and of the script that picks the jobs it reads: a merge collects
# once per PR and must not download logs each time.
causes_cache="$KOGUT_HOME/.kogut/causes"
mkdir -p "$causes_cache"
find "$causes_cache" -type f -mtime +30 -delete 2>/dev/null || true
causes_table="$(cat "$KOGUT_ROOT/scripts/causes.jq" "$KOGUT_ROOT/scripts/run-cause.sh" | cksum | awk '{ print $1 }')"
run_cause() {
  local cached="$causes_cache/$1-$2-$3-$causes_table.json" out="" status=0
  if [ -s "$cached" ]; then
    cat "$cached"
    return
  fi
  out="$("$KOGUT_ROOT/scripts/run-cause.sh" "$1" "$2" 2>/dev/null </dev/null)" || status=$?
  if ! jq -e 'type == "object" and has("kind")' <<<"$out" >/dev/null 2>&1; then
    echo '{"kind": "unknown", "signature": null}'
    return
  fi
  [ "$status" -ne 0 ] || printf '%s\n' "$out" >"$cached"
  printf '%s\n' "$out"
}

# The latest runs of a workflow on the default branch, newest first, as
# {"<id>": [run, ...]}. GitHub goes by the branch's name alone, so a pull request
# from the `main` of a fork is listed with the runs of main: its failure would
# make main red, and its success would hide a red one. Such runs are dropped,
# and when they took places on a full page a longer one is read, so that a busy
# fork cannot push main's own runs out. $5 is a field to add to each run.
branch_runs() {
  local full="$1" id="$2" branch="$3" count="$4" extra="$5" keep="$4" page
  while :; do
    page="$(gh api "repos/$full/actions/workflows/$id/runs?branch=$branch&per_page=$count&exclude_pull_requests=true" \
      --jq "[.workflow_runs[] | {id, event, status, conclusion, created_at, run_attempt, head_sha,
              triggered_by: .triggering_actor.login, url: .html_url$extra,
              fork: (.head_repository.full_name != .repository.full_name)}]" </dev/null)"
    [ "$count" -lt 100 ] || break
    jq -e --argjson n "$count" 'length >= $n and any(.[]; .fork)' <<<"$page" >/dev/null || break
    count=100
  done
  jq --arg id "$id" --argjson keep "$keep" '{($id): (map(select(.fork | not) | del(.fork)) | .[:$keep])}' <<<"$page"
}

# How a push starts a workflow, from its file on stdin: "every" when nothing but
# the branch decides, "paths" when only a push that touches some files does, and
# nothing when its `on:` names no push. signals.jq waits for a verdict on the
# head of the default branch from the first kind alone, since the second may
# have no run there at all. Branches are not read: a push that starts it on the
# default branch shows among its runs.
push_trigger() {
  awk '
    function answer(text) { print (text ~ /paths(-ignore)?["\047]?[ \t]*:/ ? "paths" : "every"); done = 1; exit }
    { sub(/\r$/, ""); sub(/(^|[ \t])#.*$/, "") }
    /^[ \t]*$/ { next }
    { indent = match($0, /[^ \t]/) - 1 }
    indent == 0 {
      if (in_push) exit
      in_on = ($0 ~ /^["\047]?on["\047]?[ \t]*:/)
      level = 0
      # "on: push", "on: [push, pull_request]" or "on: {push: {paths: [src/**]}}".
      if (in_on && $0 ~ /[^A-Za-z_-]push([^A-Za-z_-]|$)/) answer($0)
      next
    }
    !in_on { next }
    level == 0 { level = indent }
    indent <= level {
      if (in_push) exit
      if ($0 ~ /^[ \t]*-[ \t]+["\047]?push["\047]?[ \t]*$/) answer("")
      if ($0 ~ /^[ \t]*["\047]?push["\047]?[ \t]*:/) { in_push = 1; block = $0 }
      next
    }
    in_push { block = block "\n" $0 }
    END { if (in_push && !done) answer(block) }'
}

# The security updates Dependabot said it cannot make, from the runs of its
# Dependabot Updates workflow as dependabot-run.jq read their titles. A run
# names one package, or several for a group's update (ephemeral-k8s-test-envs
# groups its security updates). The newest finished run that names a directory
# and package is Dependabot's latest word on it. A red one's cause is read as
# above, cached per attempt, at most 15 runs per repository, newest first (100
# runs hold up to 9 such in flakemetry and 7 in mobile). Only
# security-update-not-possible counts, for the packages its table of errors
# names among those of the run's title; a run that names one package and a
# table that names none still counts for that one. signals.jq lets kogut take on
# a medium alert for that package in that directory (decided by the owner on
# 2026-12-14), and proposes dismissing a low one. Past 15 runs, when a cause
# could not be read, or when the table names none of the title's packages, the
# status is "partial", and an open alerts issue stays open. Prints {status,
# not_possible: [{ecosystem, directory, package, run}]}. The table's names stay
# out of it: every name it prints comes from the run's title. $3 is how many
# runs were asked for: when as many came, older ones may exist, and
# oldest_run_at says how far back this reading goes, so that signals.jq does not
# take an alert from before it for one Dependabot said nothing about. In
# mobile-task-manager-automation 30 newer runs pushed out the word on two
# minimatch alerts on 2026-11-30, a week before they were fixed.
not_possible() {
  local repo="$1" runs="$2" asked="$3" status=ok n=0 line id attempt cause found items=""
  while read -r line; do
    n=$((n + 1))
    if [ "$n" -gt 15 ]; then
      status=partial
      break
    fi
    id="$(jq -r .id <<<"$line")" attempt="$(jq -r .attempt <<<"$line")"
    cause="$(run_cause "$repo" "$id" "$attempt")"
    [ -s "$causes_cache/$repo-$id-$attempt-$causes_table.json" ] || status=partial
    found="$(jq -cn --argjson cause "$cause" --argjson line "$line" '
      if ($cause | type) != "object" or $cause.signature != "security-update-not-possible" then {partial: false, items: []}
      else ([($cause.packages // [])[] | select(IN($line.named[]))]
            | if . == [] and ($cause.packages // []) == [] and ($line.named | length) == 1 then $line.named else . end) as $hit
        | {partial: ($hit == []), items: [$line.pairs[] | select(.package | IN($hit[]))]}
      end')"
    [ "$(jq -r .partial <<<"$found")" = false ] || status=partial
    items="$items$(jq -c '.items[]' <<<"$found")
"
  done < <(jq -c '[.[][] | select(.status == "completed" and (.conclusion | IN("success", "failure")) and .update != null)]
      | reduce (.[] | . as $r | .update.packages | unique | .[] | {key: "\($r.update.directory)\t\(.)", package: ., run: $r}) as $p
          ({}; if has($p.key) then . else .[$p.key] = $p end)
      | [.[] | select(.run.conclusion == "failure")] | group_by(.run.id)
      | map(.[0].run as $r | {id: $r.id, attempt: ($r.run_attempt // 1), at: $r.created_at,
          named: ($r.update.packages | unique),
          pairs: [.[] | {ecosystem: $r.update.ecosystem, directory: $r.update.directory, package,
            run: {id: $r.id, at: $r.created_at, url: $r.url}}] | sort_by(.directory, .package)})
      | sort_by(.at) | reverse | .[]' "$runs")
  jq --arg status "$status" --arg items "$items" --argjson asked "$asked" '
    [.[][]] as $read
    | {status: $status, not_possible: [$items | split("\n")[] | select(. != "") | fromjson]}
    + (if ($read | length) >= $asked then {oldest_run_at: ([$read[].created_at] | min)} else {} end)' "$runs"
}

# A file of a repository at a commit, kept for the run, since the PRs of one
# repository share their base. Fails with gh's words on stderr.
file_at() {
  local full="$1" ref="$2" path="$3" kept part
  kept="$tmp/files/${full//\//_}/$ref/${path//\//%}"
  if ! [ -e "$kept" ]; then
    mkdir -p "${kept%/*}"
    # Under a name of its own until it is whole, since PRs are read side by side.
    part="$(mktemp "${kept%/*}/.part.XXXXXX")"
    if ! gh api -H 'Accept: application/vnd.github.raw+json' "repos/$full/contents/$path?ref=$ref" >"$part"; then
      rm -f "$part"
      return 1
    fi
    mv "$part" "$kept"
  fi
  cat "$kept"
}

# What a PR of kogut's or Dependabot's newly locks, which the cooldowns in
# signals.jq read: each lockfile the PR changes, read at its head and at the tip
# of its base, and the releases only the head locks. A lockfile the base does not
# have locks nothing there. A lockfile kogut does not read, or a read that fails,
# goes into unread. $6, when given, is a file with the paths the PR changes, and
# otherwise they are asked for. Leaves new, lockfiles and unread in $5, for
# pr_dates.
pr_locks() {
  local full="$1" n="$2" base="$3" head="$4" work="$5" files f name side ref i=0
  mkdir -p "$work"
  : >"$work/new"
  : >"$work/unread"
  : >"$work/lockfiles"
  if ! [[ "$base" =~ ^[0-9a-f]{40}$ && "$head" =~ ^[0-9a-f]{40}$ ]]; then
    echo "the PR's base or head commit is unknown" >>"$work/unread"
    files=""
  elif [ -n "${6:-}" ]; then
    files="$(cat "$6")"
  elif ! files="$(gh api --paginate "repos/$full/pulls/$n/files?per_page=100" \
    --jq '.[] | select(.status != "removed") | .filename' 2>/dev/null)"; then
    echo "the files the PR changes could not be read" >>"$work/unread"
    files=""
  fi
  while IFS= read -r f; do
    name="${f##*/}"
    case "$name" in
      package-lock.json | npm-shrinkwrap.json | pnpm-lock.yaml) ;;
      *.lock | *.lockb | *.lockfile | *-lock.json | *-lock.yaml | *.lock.json | go.sum)
        echo "$f" >>"$work/lockfiles"
        echo "$f is a lockfile kogut does not read" >>"$work/unread"
        continue
        ;;
      *) continue ;;
    esac
    echo "$f" >>"$work/lockfiles"
    if ! [[ "$f" =~ ^[A-Za-z0-9._/@-]+$ ]]; then
      echo "$f is a path kogut does not request" >>"$work/unread"
      continue
    fi
    i=$((i + 1))
    for side in base head; do
      ref="$base"
      [ "$side" = base ] || ref="$head"
      mkdir -p "$work/$i/$side"
      if ! file_at "$full" "$ref" "$f" >"$work/$i/$side/$name" 2>"$work/err"; then
        rm -f "$work/$i/$side/$name"
        if [ "$side" = head ] || ! grep -q 'HTTP 404' "$work/err"; then
          echo "$f could not be read at the $side" >>"$work/unread"
          continue 2
        fi
      fi
    done
    if ! "$KOGUT_ROOT/scripts/releases.sh" new "$work/$i/base/$name" "$work/$i/head/$name" \
      >>"$work/new" 2>"$work/err"; then
      echo "$f: $(tail -n 1 "$work/err" | sed 's/^releases: //')" >>"$work/unread"
    fi
  done <<<"$files"
}

# When npm published what pr_locks left in $1, as releases.sh dates it. npm's
# answers are shared by the whole run, so each package is asked for once. Prints
# {lockfiles, count, youngest, recent, unread}.
export KOGUT_NPM_CACHE="$tmp/npm"
cooldown="$(kogut_policy cooldown_days)"
pr_dates() {
  local work="$1" published
  published='{"count": 0, "youngest": null, "recent": [], "unread": []}'
  if [ -s "$work/new" ] &&
    ! published="$("$KOGUT_ROOT/scripts/releases.sh" published "$cooldown" <"$work/new" 2>"$work/err")"; then
    echo "the new releases could not be dated: $(tail -n 1 "$work/err" | sed 's/^releases: //')" >>"$work/unread"
    published='{"count": 0, "youngest": null, "recent": [], "unread": []}'
  fi
  jq -n --argjson p "$published" --rawfile lockfiles "$work/lockfiles" --rawfile unread "$work/unread" \
    '{lockfiles: ($lockfiles | split("\n") | map(select(. != ""))), count: $p.count, youngest: $p.youngest,
      recent: $p.recent, unread: (($unread | split("\n") | map(select(. != ""))) + $p.unread)}'
}

# Prints a file from a repository's default branch. Returns 1 when the file does
# not exist and 2 when it could not be read, so a failed request cannot pass for
# a missing file.
branch_file() {
  local full="$1" branch="$2" path="$3" err="$4" out
  if out="$(gh api -H 'Accept: application/vnd.github.raw' "repos/$full/contents/$path?ref=$branch" 2>"$err")"; then
    printf '%s\n' "$out"
    return 0
  fi
  grep -q 'HTTP 404' "$err" && return 1
  return 2
}

# What the default branch's docs say about Node, and how old the social preview
# is next to the page it is rendered from, as $dir/docs.json and
# $dir/social-preview.json. One GraphQL call lists README.md, CONTRIBUTING.md,
# the Markdown under docs/ to three levels down, and the two preview files with
# the last commit of each. A second reads the documents chosen: README and
# CONTRIBUTING first, then docs/ by path, at most 30 files of up to 64 KB each
# and 512 KB in all. A decision record under adr/ is history rather than a
# requirement and is not read, and a path outside the usual characters is not
# requested. Repository text is untrusted, so doc-node.jq reduces each document
# to the Node majors it states, and only those numbers and the file's path
# reach the snapshot. A failed read leaves its part unavailable, never empty.
docs_read() {
  local repo="$1" branch="$2" dir="$3" listing chosen query fields path texts found files count i=0
  local args=()
  echo '{"status": "unavailable", "files": [], "read": 0, "skipped": 0}' >"$dir/docs.json"
  echo '{"status": "unavailable"}' >"$dir/social-preview.json"
  [[ "$branch" =~ ^[A-Za-z0-9._/-]+$ ]] || return 0
  # shellcheck disable=SC2016 # these are GraphQL variables
  if ! listing="$(gh api graphql -f owner="$owner" -f name="$repo" -f head="$branch" \
    -f readme="$branch:README.md" -f contributing="$branch:CONTRIBUTING.md" -f docs="$branch:docs" \
    -f html="$branch:.github/assets/social-preview.html" -f png="$branch:.github/assets/social-preview.png" -f query='
    query($owner: String!, $name: String!, $head: String!, $readme: String!, $contributing: String!,
          $docs: String!, $html: String!, $png: String!) {
      repository(owner: $owner, name: $name) {
        readme: object(expression: $readme) { ... on Blob { byteSize } }
        contributing: object(expression: $contributing) { ... on Blob { byteSize } }
        docs: object(expression: $docs) {
          ... on Tree { entries { path type size object {
            ... on Tree { entries { path type size object {
              ... on Tree { entries { path type size } } } } } } } }
        }
        html: object(expression: $html) { ... on Blob { byteSize } }
        png: object(expression: $png) { ... on Blob { byteSize } }
        head: object(expression: $head) {
          ... on Commit {
            html: history(first: 1, path: ".github/assets/social-preview.html") { nodes { committedDate } }
            png: history(first: 1, path: ".github/assets/social-preview.png") { nodes { committedDate } }
          }
        }
      }
    }' 2>/dev/null)" || ! jq -e '.data.repository | type == "object"' <<<"$listing" >/dev/null 2>&1; then
    return 0
  fi
  jq -c '.data.repository | {status: "ok", html: (.html != null), png: (.png != null),
      html_at: (.head.html.nodes[0].committedDate? // null), png_at: (.head.png.nodes[0].committedDate? // null)}' \
    <<<"$listing" >"$dir/social-preview.json"
  chosen="$(jq -c '.data.repository as $r
    | ([(if $r.readme.byteSize? then {path: "README.md", size: $r.readme.byteSize} else empty end),
        (if $r.contributing.byteSize? then {path: "CONTRIBUTING.md", size: $r.contributing.byteSize} else empty end)]
       + ([$r.docs | .. | objects | select(.type? == "blob" and ((.path? // "") | endswith(".md")))
           | select(.path | split("/")[1:-1] | any(ascii_downcase | IN("adr", "adrs")) | not)
           | {path, size: (.size // 0)}] | sort_by(.path)))
    | reduce .[] as $f ({read: [], skipped: 0, bytes: 0};
        if ($f.path | test("^[A-Za-z0-9._/-]+$") | not) or $f.size > 65536
          or (.read | length) >= 30 or .bytes + $f.size > 524288
        then .skipped += 1
        else .read += [$f.path] | .bytes += $f.size end)' <<<"$listing")"
  if [ "$(jq '.read | length' <<<"$chosen")" -eq 0 ]; then
    jq -c '{status: "ok", files: [], read: 0, skipped}' <<<"$chosen" >"$dir/docs.json"
    return 0
  fi
  # One variable and one alias per document, so no path is written into the query.
  # shellcheck disable=SC2016 # these are GraphQL variables
  query='query($owner: String!, $name: String!'
  fields=''
  while IFS= read -r path; do
    query="$query, \$f$i: String!"
    fields="$fields f$i: object(expression: \$f$i) { ... on Blob { text isBinary isTruncated } }"
    args+=(-f "f$i=$branch:$path")
    i=$((i + 1))
  done < <(jq -r '.read[]' <<<"$chosen")
  query="$query) { repository(owner: \$owner, name: \$name) {$fields } }"
  # A file that changed into something else between the two calls is skipped.
  if texts="$(gh api graphql -f owner="$owner" -f name="$repo" "${args[@]}" -f query="$query" 2>/dev/null)" &&
    jq -e '.data.repository | type == "object"' <<<"$texts" >/dev/null 2>&1 &&
    found="$(jq -c --argjson chosen "$chosen" '.data.repository as $r
        | [$chosen.read | to_entries[] | {path: .value,
            text: ($r["f\(.key)"] | if . == null or .isBinary or .isTruncated then null else .text end)}]' <<<"$texts")" &&
    files="$(jq -c -f "$KOGUT_ROOT/scripts/doc-node.jq" <<<"$found")" &&
    count="$(jq '[.[] | select(.text != null)] | length' <<<"$found")"; then
    jq -cn --argjson files "$files" --argjson chosen "$chosen" --argjson read "$count" \
      '{status: "ok", files: $files, read: $read, skipped: ($chosen.skipped + ($chosen.read | length) - $read)}' \
      >"$dir/docs.json"
  fi
}

# What waits on the default branch for a release, as $dir/release.json. One
# GraphQL call says whether the repository versions with changesets
# (.changeset/config.json), lists .changeset/, and reads the latest GitHub
# release with the commits on the default branch since its tag, oldest first, at
# most 100. Only when changesets wait does a second call read them, at most 50
# files of up to 64 KB, each with the date of the last commit that touched it.
# Repository text is untrusted, so changeset.jq reduces a changeset to the
# packages and bumps its frontmatter names, a commit is kept as its date and its
# Conventional Commit type from a fixed list, and a tag only when it is made of
# plain characters. No other text reaches the snapshot, file names included. A
# failed read leaves its part unavailable, never empty.
release_read() {
  local repo="$1" branch="$2" dir="$3" listing found chosen query fields history path texts files i=0
  local args=()
  echo '{"status": "unavailable", "changesets": null, "latest": null}' >"$dir/release.json"
  [[ "$branch" =~ ^[A-Za-z0-9._/-]+$ ]] || return 0
  # shellcheck disable=SC2016 # these are GraphQL variables
  if ! listing="$(gh api graphql -f owner="$owner" -f name="$repo" -f head="$branch" \
    -f config="$branch:.changeset/config.json" -f changesets="$branch:.changeset" -f query='
    query($owner: String!, $name: String!, $head: String!, $config: String!, $changesets: String!) {
      repository(owner: $owner, name: $name) {
        config: object(expression: $config) { ... on Blob { byteSize } }
        changesets: object(expression: $changesets) { ... on Tree { entries { name type object { ... on Blob { byteSize } } } } }
        latestRelease {
          tagName publishedAt url
          tag { compare(headRef: $head) { status aheadBy commits(first: 100) { nodes { committedDate messageHeadline } } } }
        }
      }
    }' 2>/dev/null)" || ! jq -e '.data.repository | type == "object"' <<<"$listing" >/dev/null 2>&1; then
    return 0
  fi
  found="$(jq -c '.data.repository as $r
    | def date: if type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$") then . else null end;
      def kind: (.messageHeadline // "" | capture("^(?<type>[a-z]+)(?:\\([^()]*\\))?(?<bang>!?):")) // null;
    {status: "ok",
     changesets: (if $r.config == null then null else
       [($r.changesets.entries // [])[] | select(.type == "blob" and (.name | endswith(".md")) and .name != "README.md")
         | {name, size: (.object.byteSize // 0)}] | sort_by(.name)
       | reduce .[] as $f ({read: [], skipped: 0};
           if ($f.name | test("^[A-Za-z0-9._-]+$") | not) or $f.size > 65536 or (.read | length) >= 50
           then .skipped += 1 else .read += [$f.name] end) end),
     latest: ($r.latestRelease | if . == null then null else {
       tag: (.tagName | if type == "string" and test("^[A-Za-z0-9@._/+-]{1,100}$") then . else null end),
       published_at: (.publishedAt | date),
       url: (.url | if type == "string" and test("^https://github\\.com/[A-Za-z0-9._/@%+-]+$") then . else null end),
       compare: (.tag.compare.status // null | if type == "string" and test("^[A-Z]+$") then ascii_downcase else null end),
       ahead: (.tag.compare.aheadBy // null | if type == "number" then . else null end),
       commits: [.tag.compare.commits.nodes[]? | kind as $k
         | {at: (.committedDate | date),
            type: (if $k != null and ($k.type | IN("feat", "fix", "perf", "revert", "docs", "style", "refactor",
                     "test", "build", "ci", "chore")) then $k.type else "other" end),
            breaking: ($k != null and $k.bang == "!")}]} end)}' <<<"$listing")" || return 0
  chosen="$(jq -c '.changesets' <<<"$found")"
  if [ "$chosen" = null ]; then
    printf '%s\n' "$found" >"$dir/release.json"
    return 0
  fi
  if [ "$(jq '.read | length' <<<"$chosen")" -eq 0 ]; then
    jq -c '.changesets |= {status: "ok", files: [], skipped}' <<<"$found" >"$dir/release.json"
    return 0
  fi
  # One variable and one alias per changeset for its text and its last commit,
  # so no file name is written into the query.
  # shellcheck disable=SC2016 # these are GraphQL variables
  query='query($owner: String!, $name: String!, $head: String!'
  fields=''
  history=''
  while IFS= read -r path; do
    query="$query, \$f$i: String!, \$p$i: String!"
    fields="$fields f$i: object(expression: \$f$i) { ... on Blob { text isTruncated } }"
    history="$history h$i: history(path: \$p$i, first: 1) { nodes { committedDate } }"
    args+=(-f "f$i=$branch:.changeset/$path" -f "p$i=.changeset/$path")
    i=$((i + 1))
  done < <(jq -r '.read[]' <<<"$chosen")
  query="$query) { repository(owner: \$owner, name: \$name) {$fields head: object(expression: \$head) { ... on Commit {$history } } } }"
  if texts="$(gh api graphql -f owner="$owner" -f name="$repo" -f head="$branch" "${args[@]}" -f query="$query" 2>/dev/null)" &&
    jq -e '.data.repository | type == "object"' <<<"$texts" >/dev/null 2>&1 &&
    files="$(jq -c --argjson chosen "$chosen" '.data.repository as $r
        | [$chosen.read | keys[] | {
            text: ($r["f\(.)"] | if . == null or .isTruncated then null else .text end),
            at: ($r.head["h\(.)"].nodes[0].committedDate? // null)}]' <<<"$texts" |
      jq -c -f "$KOGUT_ROOT/scripts/changeset.jq")"; then
    jq -c --argjson files "$files" '.changesets |= {status: "ok", files: $files, skipped}' <<<"$found" >"$dir/release.json"
  else
    jq -c '.changesets |= {status: "unavailable", files: [], skipped}' <<<"$found" >"$dir/release.json"
  fi
}

# Raw state of one repository, as JSON on stdout. It runs in a subshell of its
# own, so a read token stays with its repository.
collect_repo() {
  local repo="$1" full="$owner/$1" dir="$tmp/$1" branch id
  mkdir -p "$dir/runs"

  kogut_read_env "$repo"
  gh api "repos/$full" >"$dir/repo.json"
  branch="$(jq -r '.default_branch' "$dir/repo.json")"

  # pushed_at moves with a push to any branch, but scheduled workflows stop
  # after 60 days without commits on the default branch, so idleness is
  # measured from its head.
  local last_commit
  last_commit="$(api_or '{}' "repos/$full/commits/$branch" --jq '{sha, date: .commit.committer.date}')"

  gh pr list -R "$full" --state open --limit 100 \
    --json number,title,body,author,isDraft,createdAt,mergeable,mergeStateStatus,statusCheckRollup,headRefName,headRefOid,baseRefName,url \
    >"$dir/prs.json"

  # kogut's own PRs also carry their commits, reviews and comments, which the
  # follow-up rules in signals.jq read: the owner's feedback, and the follow-up
  # commits policy.followup_limit counts. Each PR the list above names as
  # kogut's is read on its own, one request per PR and none in a repository
  # without one. One list of them with all that nested had to stop at 10,
  # because GitHub refuses a query whose nested commits and authors could
  # exceed 500,000 nodes, and a PR past the tenth came back with no feedback
  # and no attempts. A read that fails, or answers with something else, is
  # left out here, and the merge below marks that PR's timeline unread, which
  # signals.jq neither follows up nor hands to the owner.
  local app_login pr_n pr_base pr_head
  app_login="app/$(kogut_app_slug)"
  : >"$dir/kogut-prs.jsonl"
  while read -r pr_n; do
    gh pr view "$pr_n" -R "$full" --json number,commits,reviews,comments,baseRefOid,headRefOid </dev/null 2>/dev/null |
      jq -c --argjson n "$pr_n" 'select(.number == $n and (.commits | type) == "array"
        and (.reviews | type) == "array" and (.comments | type) == "array")' >>"$dir/kogut-prs.jsonl" 2>/dev/null || true
  done < <(jq -r --arg app "$app_login" '.[] | select(.author.login == $app) | .number' "$dir/prs.json")
  jq -s . "$dir/kogut-prs.jsonl" >"$dir/kogut-prs.json"
  # What each of them newly locks, as pr_locks and pr_dates above read it.
  mkdir -p "$dir/releases"
  while read -r pr_n pr_base pr_head; do
    pr_locks "$full" "$pr_n" "$pr_base" "$pr_head" "$dir/releases/$pr_n" </dev/null
    pr_dates "$dir/releases/$pr_n" </dev/null |
      jq -c --arg n "$pr_n" '{($n): .}' >"$dir/releases/$pr_n.json" || rm -f "$dir/releases/$pr_n.json"
  done < <(jq -r '.[] | "\(.number) \(.baseRefOid) \(.headRefOid)"' "$dir/kogut-prs.json")
  find "$dir/releases" -maxdepth 1 -name '*.json' -exec cat {} + | jq -s 'add // {}' >"$dir/releases.json"
  jq --slurpfile r "$dir/releases.json" 'map(. + {new_releases: $r[0][.number | tostring]})' \
    "$dir/kogut-prs.json" >"$dir/kogut-prs.tmp" && mv "$dir/kogut-prs.tmp" "$dir/kogut-prs.json"

  # Dependabot's PRs carry the date of their head commit and their latest
  # comments, where Dependabot says why it cannot rebase and where kogut's own
  # commands show. Asking for the last few of each keeps the query small. The head
  # commit's message and authors are what the auto-merge rule reads.
  # No comments would read as no command asked and no answer from Dependabot on
  # this head, so the same command could go out again under the owner's login.
  # A read that fails, or a Dependabot PR it did not return, leaves that PR's
  # timeline unread instead, and signals.jq offers no command or retry for it.
  # The commits at both ends and the files each PR changes say what to read for
  # its cooldown, below.
  # shellcheck disable=SC2016 # $owner and $name are GraphQL variables
  gh api graphql -F owner="$owner" -F name="$repo" -f query='
    query($owner: String!, $name: String!) {
      repository(owner: $owner, name: $name) {
        pullRequests(states: OPEN, first: 100) {
          nodes {
            number
            author { login }
            baseRefOid
            files(first: 100) { totalCount nodes { path changeType } }
            commits(last: 1) { nodes { commit { committedDate message authors(first: 5) { nodes { user { login } } } } } }
            comments(last: 10) { nodes { author { login } createdAt body } }
          }
        }
      }
    }' --jq '[.data.repository.pullRequests.nodes[] | select(.author.login == "dependabot")
      | {number, head_committed_at: .commits.nodes[0].commit.committedDate,
         head_message: .commits.nodes[0].commit.message,
         head_authors: [.commits.nodes[0].commit.authors.nodes[]? | .user.login],
         base_sha: .baseRefOid,
         files: (if (.files.totalCount // 101) > 100 then null else [.files.nodes[] | select(.changeType != "DELETED") | .path] end),
         comments: [.comments.nodes[] | {author: {login: .author.login}, createdAt, body: .body[0:500]}]}]' \
    >"$dir/dependabot-prs.json" 2>/dev/null || echo null >"$dir/dependabot-prs.json"

  # What each of Dependabot's npm PRs newly locks, dated as kogut's are, because
  # Dependabot takes an open PR to a newer release in place: its age says nothing
  # about the release then (restful-booker-api-testing #146 got one out 16 days
  # after it was opened). Only a PR that changes npm's files and nothing else is
  # read, so nothing it carries stays undated and unsaid; for any other, an
  # action, an image or a gem, unread says that nothing was dated, and
  # signals.jq goes by the PR's head. The base's lockfiles come first, once for
  # all the PRs that share them, then each PR's own, six PRs at a time; and they
  # are dated one after another, so that each package is asked for once.
  mkdir -p "$dir/carried"
  local reading=0 lockfile
  jq -c --slurpfile d "$dir/dependabot-prs.json" '[.[] | select(.author.login == "app/dependabot") | . as $pr
      | ($d[0] // [])[] | select(.number == $pr.number and (.files | type) == "array" and .files != []
          and all(.files[]; split("/")[-1] | IN("package.json", "package-lock.json", "npm-shrinkwrap.json", "pnpm-lock.yaml", "pnpm-workspace.yaml")))
      | {number, base: (.base_sha // "unknown"), head: $pr.headRefOid, files}]' "$dir/prs.json" >"$dir/npm-prs.json"
  while IFS=$'\t' read -r pr_base lockfile; do
    file_at "$full" "$pr_base" "$lockfile" </dev/null >/dev/null 2>&1 &
  done < <(jq -r '[.[] | .base as $b | .files[] | select(test("^[A-Za-z0-9._/@-]+$")
      and (split("/")[-1] | IN("package-lock.json", "npm-shrinkwrap.json", "pnpm-lock.yaml"))) | [$b, .]]
    | unique[] | select(.[0] | test("^[0-9a-f]{40}$")) | @tsv' "$dir/npm-prs.json")
  wait
  while IFS=$'\t' read -r pr_n pr_base pr_head; do
    jq -r --argjson n "$pr_n" '.[] | select(.number == $n) | .files[]' "$dir/npm-prs.json" >"$dir/carried/$pr_n.files"
    pr_locks "$full" "$pr_n" "$pr_base" "$pr_head" "$dir/carried/$pr_n" "$dir/carried/$pr_n.files" </dev/null &
    reading=$((reading + 1))
    if [ "$reading" -ge 6 ]; then
      wait
      reading=0
    fi
  done < <(jq -r '.[] | [.number, .base, .head] | @tsv' "$dir/npm-prs.json")
  wait
  while IFS= read -r pr_n; do
    pr_dates "$dir/carried/$pr_n" </dev/null |
      jq -c --arg n "$pr_n" '{($n): .}' >"$dir/carried/$pr_n.json" || rm -f "$dir/carried/$pr_n.json"
  done < <(jq -r '.[].number' "$dir/npm-prs.json")
  find "$dir/carried" -maxdepth 1 -name '*.json' -exec cat {} + | jq -s 'add // {}' >"$dir/carried.json"
  # A kogut PR its own read did not return has its timeline unread, and with no
  # answer on what it locks it counts as unread there too, so it is held rather
  # than passed. A Dependabot PR the read above did not return has its timeline
  # unread.
  jq --slurpfile kogut "$dir/kogut-prs.json" --slurpfile dependabot "$dir/dependabot-prs.json" \
    --slurpfile carried "$dir/carried.json" --arg app "$app_login" \
    '($dependabot[0] // [] | map(del(.files, .base_sha))) as $timelines
    | map(. as $pr | . + ([$kogut[0][], $timelines[] | select(.number == $pr.number)][0] // {})
      | if .author.login == $app then
          (if [$kogut[0][] | select(.number == $pr.number)] == [] then .timeline_unread = true else . end)
          | (if .new_releases == null then
               .new_releases = {lockfiles: [], count: 0, youngest: null, recent: [], unread: ["what the PR locks could not be read"]}
             else . end)
        elif .author.login == "app/dependabot" then
          (if [$timelines[] | select(.number == $pr.number)] == [] then .timeline_unread = true else . end)
          | .new_releases = ($carried[0][.number | tostring]
              // {lockfiles: [], count: 0, youngest: null, recent: [], unread: ["what it carries is not only npm releases, or could not be read"]})
        else . end)' \
    "$dir/prs.json" >"$dir/prs-merged.json" && mv "$dir/prs-merged.json" "$dir/prs.json"

  gh api "repos/$full/actions/workflows?per_page=100" \
    --jq '[.workflows[] | {id, name, path, state}]' >"$dir/workflows.json"

  # Runs on the default branch only: a red PR is the PR's business, a red main
  # is the repository's. Each workflow also records, from its file on the default
  # branch, whether it can be started by hand and takes inputs then, whether its
  # schedule can cancel a run started by hand, whether it deploys to Pages and
  # whether every push starts it; and, when it is red, why its latest run failed.
  # Every flag is false when the file says nothing, and false is the side that
  # acts: a retry of a Pages deploy, a dispatch its schedule would cancel. So a
  # read that fails must not pass for a file without those lines: it leaves the
  # file "unread", and signals.jq then runs nothing for the workflow. Only
  # GitHub's 404 means there is no file ("missing"), as for its own dynamic
  # workflows, such as Dependabot Updates, whose paths name none and are not
  # requested. A path outside the usual characters is not requested either, and
  # stays unread.
  mkdir -p "$dir/dispatch"
  local path text dispatchable inputs declared scheduled cancels pages push latest cause workflow_file read_status updates
  echo '{"status": "ok", "not_possible": []}' >"$dir/not-possible.json"
  while read -r id path; do
    # A Dependabot Updates run's title names the update; dependabot-run.jq keeps
    # only what it names and drops the title. No other run's title is read, the
    # Dependency Graph's (dynamic/dependabot/update-graph) included. Every push
    # can start one such run per package and directory, so 30 of them reached 40
    # hours back in flakemetry: 100 are read, GitHub's most for a page, and the
    # snapshot keeps as many as of any other workflow.
    if [ "$path" = dynamic/dependabot/dependabot-updates ]; then
      updates=100
      branch_runs "$full" "$id" "$branch" "$updates" ", title: .display_title" >"$dir/updates.raw"
      jq -f "$KOGUT_ROOT/scripts/dependabot-run.jq" "$dir/updates.raw" >"$dir/updates.json"
      jq --argjson n "$window" 'map_values(.[:$n])' "$dir/updates.json" >"$dir/runs/$id.json"
    else
      updates=""
      branch_runs "$full" "$id" "$branch" "$window" "" >"$dir/runs/$id.json"
    fi
    workflow_file=ok text=""
    case "$path" in
      dynamic/*) workflow_file=missing ;;
      *)
        if [[ "$path" =~ ^[A-Za-z0-9._/-]+$ ]]; then
          read_status=0
          text="$(branch_file "$full" "$branch" "$path" "$dir/workflow.err" </dev/null)" || read_status=$?
          case "$read_status" in
            0) ;;
            1) workflow_file=missing ;;
            *) workflow_file=unread ;;
          esac
        else
          workflow_file=unread
        fi
        ;;
    esac
    dispatchable=false inputs=false scheduled=false cancels=false pages=false
    if grep -Eq '^[^#]*workflow_dispatch' <<<"$text"; then
      dispatchable=true
      # dispatch-inputs.awk names the inputs, or fails on a form it cannot read
      # with certainty. Such a file takes inputs too, unless it says the word
      # nowhere: a wrong yes only holds a run back.
      if declared="$(awk -f "$KOGUT_ROOT/scripts/dispatch-inputs.awk" <<<"$text" 2>/dev/null)"; then
        [ -z "$declared" ] || inputs=true
      elif grep -Eq "^[^#]*inputs[\"']?[[:space:]]*:" <<<"$text"; then
        inputs=true
      fi
    fi
    if grep -Eq '^[^#]*cron:' <<<"$text"; then scheduled=true; fi
    # An expression can turn it on as well, so only a plain false is off. The
    # second grep reads all its input: with -q it could exit before the first is
    # done writing, and under pipefail the first one's SIGPIPE would read as no.
    if grep -E '^[^#]*cancel-in-progress:' <<<"$text" | grep -Ev ':[[:space:]]*false' >/dev/null; then cancels=true; fi
    if grep -Eq '^[^#]*actions/(deploy-pages|upload-pages-artifact)' <<<"$text"; then pages=true; fi
    push="$(push_trigger <<<"$text")"
    # The same "latest" that health in signals.jq judges. Dependabot's own runs
    # are not the repository's CI, but a red one is read like any other, because
    # its log says when an update cannot be made. No other dynamic run is. A run
    # GitHub refused to start has no jobs and no log, so there is nothing to read.
    latest="$(jq -r '.[] | map(select(.status == "completed"
        and (.conclusion | IN("success", "failure", "timed_out", "startup_failure")))) | .[0]
      | select(. != null and (.conclusion | IN("success", "startup_failure") | not))
      | "\(.id) \(.run_attempt // 1)"' "$dir/runs/$id.json")"
    cause=null
    case "$path" in
      dynamic/dependabot/*)
        if [ -n "$latest" ]; then cause="$(run_cause "$repo" "${latest% *}" "${latest#* }")"; fi
        [ -z "$updates" ] || not_possible "$repo" "$dir/updates.json" "$updates" >"$dir/not-possible.json"
        ;;
      dynamic/*) ;;
      *) if [ -n "$latest" ]; then cause="$(run_cause "$repo" "${latest% *}" "${latest#* }")"; fi ;;
    esac
    # Only the kind and the signature reach the snapshot: the names in
    # Dependabot's table served not_possible above and go no further.
    cause="$(jq -c 'if type == "object" then {kind, signature} else . end' <<<"$cause")"
    jq -cn --arg id "$id" --arg file "$workflow_file" --argjson dispatchable "$dispatchable" \
      --argjson inputs "$inputs" --argjson scheduled "$scheduled" --argjson cancels "$cancels" \
      --argjson pages "$pages" --arg push "$push" --argjson cause "$cause" \
      '{($id): {file: $file, dispatchable: $dispatchable, inputs: $inputs, scheduled: $scheduled, cancels: $cancels,
        pages: $pages, push: (if $push == "" then null else $push end), cause: $cause}}' \
      >"$dir/dispatch/$id.json"
  done < <(jq -r '.[] | select(.state == "active") | "\(.id) \(.path)"' "$dir/workflows.json")
  find "$dir/runs" -name '*.json' -exec cat {} + | jq -s 'add // {}' >"$dir/runs.json"
  find "$dir/dispatch" -name '*.json' -exec cat {} + | jq -s 'add // {}' >"$dir/dispatch.json"
  jq --slurpfile d "$dir/dispatch.json" 'map(. + ($d[0][.id | tostring] // {dispatchable: false}))' \
    "$dir/workflows.json" >"$dir/workflows.tmp" && mv "$dir/workflows.tmp" "$dir/workflows.json"

  # Workflows GitHub refused to start (startup_failure), on any branch and from
  # any event. The runs above are the default branch's only, so a refused
  # pull_request_target run on a PR's branch never shows there: Dependabot
  # auto-merge in ephemeral-k8s-test-envs failed that way on every PR from
  # 5 Dec 2026, unseen for three days. One call lists the repository's newest
  # refusals. Each active workflow with a file that they name gets one more call,
  # for its own runs on every branch, newest first, which signals.jq reads for
  # whether it has started since; one whose default branch has a run that
  # started after its newest refusal has, and needs no call. At most 5 such
  # calls, newest refusal first, and past that the read is partial.
  mkdir -p "$dir/startup"
  local refused startup_status=ok startup_calls=0
  if refused="$(gh api "repos/$full/actions/runs?status=startup_failure&per_page=100&exclude_pull_requests=true" \
    --jq '[.workflow_runs[] | select(.conclusion == "startup_failure") | {workflow_id, created_at}]' 2>/dev/null)"; then
    while read -r id; do
      if [ "$startup_calls" -ge 5 ]; then
        if [ "$startup_status" = ok ]; then startup_status=partial; fi
        break
      fi
      startup_calls=$((startup_calls + 1))
      if ! gh api "repos/$full/actions/workflows/$id/runs?per_page=$window&exclude_pull_requests=true" \
        --jq "{\"$id\": [.workflow_runs[] | {id, event, status, conclusion, created_at, head_branch, url: .html_url}
          + (if .head_repository.full_name != .repository.full_name then {fork: true} else {} end)]}" \
        </dev/null >"$dir/startup/$id.json" 2>/dev/null; then
        rm -f "$dir/startup/$id.json"
        startup_status=unavailable
      fi
    done < <(jq -r --slurpfile w "$dir/workflows.json" --slurpfile runs "$dir/runs.json" '
        group_by(.workflow_id) | map({id: .[0].workflow_id, at: (map(.created_at) | max)})
        | map(. as $f
            | select(any($w[0][]; .id == $f.id and .state == "active" and (.path | startswith(".github/workflows/"))))
            | select(((($runs[0][$f.id | tostring] // []) | map(select(.status == "completed"
                and (.conclusion | IN("success", "failure", "timed_out"))) | .created_at) | max) // "") <= $f.at))
        | sort_by(.at) | reverse | .[].id' <<<"$refused")
  else
    startup_status=unavailable
  fi
  find "$dir/startup" -name '*.json' -exec cat {} + | jq -s --arg s "$startup_status" '{status: $s, runs: (add // {})}' \
    >"$dir/startup.json"

  # Required checks come from classic branch protection and from rulesets; the
  # rules endpoint returns only the rulesets that actually apply to the branch.
  # The rules endpoint answers for every branch, so its failure is a failed read:
  # the merge gate still sees no required checks and blocks, but it must not be
  # reported as a gap. Classic protection answers 404 for a branch without it,
  # which means none; any other failure, such as the App reading without
  # administration, leaves classic protection unknown, here and for the branches.
  local rules classic required_unread=false protection_unread=false
  if ! rules="$(gh api "repos/$full/rules/branches/$branch" \
    --jq '[.[] | select(.type == "required_status_checks") | .parameters.required_status_checks[].context]' 2>/dev/null)"; then
    rules='[]'
    required_unread=true
  fi
  if ! classic="$(gh api "repos/$full/branches/$branch/protection/required_status_checks" \
    --jq '[.checks[].context]' 2>"$dir/classic.err")"; then
    classic='[]'
    if ! grep -q 'HTTP 404' "$dir/classic.err"; then
      required_unread=true
      protection_unread=true
    fi
  fi
  printf '%s\n%s\n' "$classic" "$rules" | jq -s 'add | unique' >"$dir/required.json"

  # A repository can have more than one page of alerts. --jq runs once per
  # page, so it emits single alerts and jq -s gathers them.
  local alerts
  if alerts="$(gh api --paginate "repos/$full/dependabot/alerts?state=open&per_page=100" \
    --jq '.[] | {number, severity: .security_advisory.severity, package: .dependency.package.name,
            summary: .security_advisory.summary,
            patched: .security_vulnerability.first_patched_version.identifier,
            vulnerable: .security_vulnerability.vulnerable_version_range, url: .html_url,
            manifest: .dependency.manifest_path, created_at}' \
    2>"$dir/alerts.err")"; then
    jq -s '{status: "ok", items: .}' <<<"$alerts" >"$dir/alerts.json"
  elif grep -q 'disabled' "$dir/alerts.err"; then
    echo '{"status": "disabled", "items": []}' >"$dir/alerts.json"
  else
    echo '{"status": "unavailable", "items": []}' >"$dir/alerts.json"
  fi

  # The repository's Actions secrets: names and dates, which is all GitHub ever
  # returns. api_or drops a partial answer and marks a failed read, so it cannot
  # pass for a repository with no secrets. --jq runs once per page. A secret kept
  # in an environment, such as a release token only main may deploy with, ages
  # like any other, so each environment's secrets come too, as <environment>/<name>.
  # One environment that cannot be read leaves the whole list unavailable.
  {
    api_or '{"status": "unavailable", "items": []}' --paginate "repos/$full/actions/secrets?per_page=100" \
      --jq '{status: "ok", items: [.secrets[] | {name, updated_at}]}'
    if environments="$(gh api --paginate "repos/$full/environments?per_page=100" --jq '.environments[]?.name' 2>/dev/null)"; then
      while IFS= read -r environment; do
        [ -n "$environment" ] || continue
        api_or '{"status": "unavailable"}' --paginate \
          "repos/$full/environments/$(jq -rn --arg e "$environment" '$e | @uri')/secrets?per_page=100" |
          jq -c --arg e "$environment" 'if .status == "unavailable" then {status: "unavailable", items: []}
            else {status: "ok", items: [.secrets[]? | {name: "\($e)/\(.name)", updated_at}]} end'
      done <<<"$environments"
    else
      echo '{"status": "unavailable", "items": []}'
    fi
  } | jq -s '{status: (if length > 0 and all(.[]; .status == "ok") then "ok" else "unavailable" end),
            items: (map(.items) | add // [])}' >"$dir/secrets.json"

  # Every branch, with its tip and the PRs that had it as their head, newest
  # first, which is what the pruning rule in signals.jq reads. Paginated, so a
  # repository with more than 100 branches is read in full, and about 2,200
  # nodes a page against GitHub's limit of 500,000. A branch with more than 20
  # PRs may lose its older ones, and without a match it stays. A failure leaves
  # the status unavailable, and then nothing counts as prunable. So does classic
  # protection that could not be read above: a token that may not read it can
  # get null for a branch's protection rule, and a protected branch would then
  # look free to delete.
  local branches
  # shellcheck disable=SC2016 # these are GraphQL variables
  if [ "$protection_unread" = false ] && branches="$(gh api graphql --paginate -F owner="$owner" -F name="$repo" -f query='
    query($owner: String!, $name: String!, $endCursor: String) {
      repository(owner: $owner, name: $name) {
        refs(refPrefix: "refs/heads/", first: 100, after: $endCursor) {
          pageInfo { hasNextPage endCursor }
          nodes {
            name
            branchProtectionRule { id }
            rules(first: 1) { totalCount }
            target { ... on Commit { oid committedDate } }
            associatedPullRequests(first: 20, orderBy: {field: UPDATED_AT, direction: DESC}) {
              nodes { number state headRefOid baseRefName isCrossRepository }
            }
          }
        }
      }
    }' --jq '.data.repository.refs.nodes[] | {name,
        protected: (.branchProtectionRule != null or .rules.totalCount > 0),
        tip: .target.oid, tip_at: .target.committedDate,
        prs: [.associatedPullRequests.nodes[] | {number, state, head: .headRefOid, base: .baseRefName, cross: .isCrossRepository}]}' \
    2>/dev/null)"; then
    jq -s '{status: "ok", items: .}' <<<"$branches" >"$dir/branches.json"
  else
    echo '{"status": "unavailable", "items": []}' >"$dir/branches.json"
  fi

  # Features: open issues labelled kogut-feature, in a repository that takes them,
  # with who added that label and who added kogut-plan-approved. feature.jq decides.
  echo '[]' >"$dir/features.json"
  if kogut_feature_enabled "$repo"; then
    gh issue list -R "$full" --state open --label kogut-feature --limit 20 \
      --json number,title,url,comments,labels >"$dir/features.json"
    for n in $(jq -r '.[].number' "$dir/features.json"); do
      gh api --paginate "repos/$full/issues/$n/events?per_page=100" --jq '.[] | select(.event == "labeled")
          | {name: .label.name, actor: .actor.login, at: .created_at}' | jq -s . >"$dir/feature-events.json"
      # shellcheck disable=SC2016 # these are jq's variables
      jq --argjson n "$n" --slurpfile e "$dir/feature-events.json" 'map(if .number == $n then . + {
          labeled: [$e[0][] | select(.name == "kogut-feature") | {actor, at}],
          approvals: [$e[0][] | select(.name == "kogut-plan-approved") | {actor, at}]} else . end)' \
        "$dir/features.json" >"$dir/features.tmp" && mv "$dir/features.tmp" "$dir/features.json"
    done
  fi

  # Tasks: open issues labelled kogut-task, with who added the label (only the
  # owner can hand kogut work) and their comments, which show whether kogut
  # has answered. The latest label decides, and GitHub gives the oldest events
  # first, so every page is read.
  gh issue list -R "$full" --state open --label kogut-task --limit 20 \
    --json number,title,body,author,url,comments >"$dir/tasks.json"
  local n
  for n in $(jq -r '.[].number' "$dir/tasks.json"); do
    gh api --paginate "repos/$full/issues/$n/events?per_page=100" \
      --jq '.[] | select(.event == "labeled" and .label.name == "kogut-task") | {actor: .actor.login, at: .created_at}' |
      jq -s . >"$dir/task-$n.json"
    jq --argjson n "$n" --slurpfile labeled "$dir/task-$n.json" \
      'map(if .number == $n then . + {labeled: $labeled[0]} else . end)' \
      "$dir/tasks.json" >"$dir/tasks.tmp" && mv "$dir/tasks.tmp" "$dir/tasks.json"
  done

  # kogut's own open issues: it takes some of them on as tasks without a label.
  gh issue list -R "$full" --state open --label kogut --author "app/$(kogut_app_slug)" --limit 50 \
    --json number,title,body,author,url,comments >"$dir/kogut-issues.json"

  # A failed read says nothing about the file, so it stays null rather than
  # passing for a missing one, which would file a false hygiene issue.
  local dependabot_config=false config_file config_status
  for config_file in .github/dependabot.yml .github/dependabot.yaml; do
    config_status=0
    branch_file "$full" "$branch" "$config_file" "$dir/file.err" >/dev/null || config_status=$?
    if [ "$config_status" -eq 0 ]; then
      dependabot_config=true
      break
    elif [ "$config_status" -ne 1 ]; then
      dependabot_config=null
    fi
  done

  # The Node pin on the default branch and the range the project declares. The
  # rules about them are in signals.jq, which also needs to know a read failed:
  # that says nothing about the pin, so it must not close an issue.
  local pin="" pin_file="" engines="" read_error=false file content status
  for file in .nvmrc .node-version; do
    status=0
    content="$(branch_file "$full" "$branch" "$file" "$dir/file.err")" || status=$?
    if [ "$status" -eq 0 ]; then
      pin_file="$file"
      pin="$(awk '{ sub(/\r$/, "") } NF && $1 !~ /^#/ { print substr($1, 1, 40); exit }' <<<"$content")"
      break
    elif [ "$status" -ne 1 ]; then
      read_error=true
      break
    fi
  done
  status=0
  content="$(branch_file "$full" "$branch" package.json "$dir/file.err")" || status=$?
  if [ "$status" -eq 0 ]; then
    engines="$(jq -r '.engines.node? // empty | tostring' <<<"$content" 2>/dev/null)" || engines=""
  elif [ "$status" -ne 1 ]; then
    read_error=true
  fi

  # What the docs say about Node, judged against that pin in signals.jq, and
  # the social preview's age next to its page.
  docs_read "$repo" "$branch" "$dir"

  # What waits for a release, judged in signals.jq against the open PRs above.
  release_read "$repo" "$branch" "$dir"

  local local_clone=false path
  path="$(kogut_repo_path "$repo")"
  [ -d "$path/.git" ] && local_clone=true

  jq -n \
    --arg name "$repo" \
    --arg path "$path" \
    --slurpfile repo "$dir/repo.json" \
    --slurpfile prs "$dir/prs.json" \
    --slurpfile workflows "$dir/workflows.json" \
    --slurpfile runs "$dir/runs.json" \
    --slurpfile required "$dir/required.json" \
    --slurpfile alerts "$dir/alerts.json" \
    --slurpfile not_possible "$dir/not-possible.json" \
    --slurpfile branches "$dir/branches.json" \
    --slurpfile secrets "$dir/secrets.json" \
    --slurpfile tasks "$dir/tasks.json" \
    --slurpfile features "$dir/features.json" \
    --slurpfile kogut_issues "$dir/kogut-issues.json" \
    --slurpfile startup "$dir/startup.json" \
    --slurpfile docs "$dir/docs.json" \
    --slurpfile social_preview "$dir/social-preview.json" \
    --slurpfile release "$dir/release.json" \
    --argjson last_commit "$last_commit" \
    --argjson dependabot_config "$dependabot_config" \
    --argjson required_unread "$required_unread" \
    --argjson local_clone "$local_clone" \
    --arg pin "$pin" \
    --arg pin_file "$pin_file" \
    --arg engines "$engines" \
    --argjson read_error "$read_error" \
    '{
      name: $name,
      repo: ($repo[0] | {default_branch, pushed_at, html_url, allow_auto_merge, delete_branch_on_merge}
        + {last_commit_at: $last_commit.date, head_sha: $last_commit.sha}),
      prs: $prs[0],
      workflows: $workflows[0],
      runs: $runs[0],
      startup: $startup[0],
      required_checks: $required[0],
      required_checks_unread: $required_unread,
      alerts: $alerts[0],
      dependabot_updates: $not_possible[0],
      branches: $branches[0],
      secrets: $secrets[0],
      tasks: $tasks[0],
      features: $features[0],
      kogut_issues: $kogut_issues[0],
      dependabot_config: $dependabot_config,
      local_clone: {path: $path, present: $local_clone},
      runtime: {
        file: (if $pin_file == "" then null else $pin_file end),
        pin: (if $pin == "" then null else $pin end),
        engines: (if $engines == "" then null else $engines end),
        read_error: $read_error
      },
      docs: $docs[0],
      social_preview: $social_preview[0],
      release: $release[0]
    }'
}

# Node's release schedule, once per run. null when it cannot be read, and then
# signals.jq judges no pin. It is public, so any of the repositories' read
# tokens can read it.
node_schedule="$(kogut_read_env "${repos[0]}" &&
  api_or null -H 'Accept: application/vnd.github.raw' repos/nodejs/Release/contents/schedule.json)" || node_schedule=null
jq -e 'type == "object"' <<<"$node_schedule" >/dev/null 2>&1 || node_schedule=null

# One background job per repository. A repository that fails to collect is
# recorded with its error instead of aborting the whole sweep.
pids=()
for r in "${repos[@]}"; do
  (collect_repo "$r" >"$tmp/$r.json" 2>"$tmp/$r.log") &
  pids+=($!)
done
for i in "${!repos[@]}"; do
  r="${repos[$i]}"
  if ! wait "${pids[$i]}"; then
    jq -n --arg name "$r" --arg error "$(tail -n 3 "$tmp/$r.log")" '{name: $name, error: $error}' >"$tmp/$r.json"
  fi
done

state="${KOGUT_STATE:-$KOGUT_HOME/.kogut/state.json}"
mkdir -p "$(dirname "$state")"
for r in "${repos[@]}"; do cat "$tmp/$r.json"; done |
  jq -s --arg owner "$owner" --slurpfile config "$KOGUT_CONFIG" --argjson schedule "$node_schedule" \
    '{generated_at: (now | todate), owner: $owner, app: $config[0].app.slug, policy: $config[0].policy,
      node_schedule: $schedule, repos: .}' >"$state"

jq -c -f "$KOGUT_ROOT/scripts/signals.jq" "$state"
