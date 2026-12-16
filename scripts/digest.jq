# The daily digest: one report per repository, rendered from the output of
# signals.jq with no judgement, so it needs no model. scripts/digest.sh sends it.
# Output: [{name, status, text}], where status is the colour of the report.
#
# Red and green mean what they mean in a /kogut report: red when the default
# branch is red, a workflow cannot start or there is a critical or high alert,
# yellow when something waits for the owner or for a /kogut run, green
# otherwise. A Node line on maintenance is only mentioned; past its end of life
# or outside engines, it makes the report yellow, and so does a secret old
# enough that it may have expired, a Node version the docs state that the pin
# disagrees with, a social preview older than its page, merged work left
# unreleased past policy.release_warn_days, a release PR the owner opened
# and has not merged, or a low alert Dependabot cannot update, which waits for
# the owner to dismiss or keep it. A part that could not be read is said and changes
# nothing. That includes a kogut PR whose commits, reviews and comments could
# not be read: it is neither kogut's work nor the owner's until a read
# succeeds. A hold, what auto-merge did today, a head of the default branch that
# CI has given no verdict on for six hours and a kogut PR waiting for the
# cooldown on what it locks are only said, and do not change the colour. PRs
# and issues show as numbers, without their titles, docs as their paths and the
# Node majors they state, and changesets as their packages and bumps, so no
# text from anyone else reaches a channel. The top of the input carries holds,
# {repo: why}, and auto_merged, today's records from auto-merge.sh.

def link: "[#\(.number)](\(.url))";
def links: map(link) | join(", ");
def line($label; $text): if $text == "" then empty else "**\($label):** \($text)" end;
def list($label; $items):
  if $items == [] then empty else "**\($label):**", ($items[] | "- \(.)") end;
def plural($n; $word): "\($n) \($word)\(if $n == 1 then "" else "s" end)";

def cooldown_only: .blockers != [] and all(.blockers[]; startswith("younger than"));

# A low alert Dependabot cannot update, from alerts.dismissable: its package in
# its manifest, each named only when it is made of plain characters.
def dismissable_alert:
  "[\(.count) low alert\(if .count == 1 then "" else "s" end) for "
  + (if (.package | type) == "string" and (.package | test("^[A-Za-z0-9._@/~-]+$")) then "`\(.package)`" else "a package" end)
  + "](\(.url))"
  + (if (.manifest | type) == "string" and (.manifest | test("^[A-Za-z0-9._@/-]+$")) then " in `\(.manifest)`" else "" end);

# Where to see what merged since the latest release: a compare view when the
# tag is a plain name, else the release's page.
def release_url($url; $branch):
  if (.tag // "" | test("^[A-Za-z0-9._-]+$")) then "\($url)/compare/\(.tag)...\($branch)"
  else .url // "\($url)/releases" end;

# What waits for a release, in one sentence, from the release signal.
def unreleased($url; $branch):
  if .mechanism == "changesets" then
    "\(.count) changeset\(if .count == 1 then " waits" else "s wait" end) for a version PR, the oldest since \(.oldest_at[0:10])"
    + (if .packages == [] then "." else ": \(.packages | map("`\(.package)` \(.bump)") | join(", "))." end)
  else
    "\(.count) change\(if .count == 1 then "" else "s" end) merged since [\(.tag // "the latest release")](\(release_url($url; $branch)))"
    + " \(if .count == 1 then "is" else "are" end) not released ("
    + (.by_type | to_entries | map("\(.value) \(.key)") | join(", "))
    + (if .breaking > 0 then ", \(.breaking) breaking" else "" end)
    + "), the oldest since \(.oldest_at[0:10])."
  end;

def report($root):
  if .error then {name, status: "yellow", text: "Could not read this repository: \(.error)"}
  else
    # Dependabot's own runs are not the repository's CI, as in findings.
    [.ci_failing[] | select(.path | startswith("dynamic/dependabot/") | not)] as $red
    | [(.ci_startup.workflows // [])[] | select(.flagged)] as $cannot_start
    | (.docs.stale // []) as $stale_docs
    | (.social_preview.stale == true) as $stale_preview
    | (.release // {}) as $rel
    | ($rel.flagged == true) as $unreleased
    # A release PR kogut opened is listed with kogut's PRs, and a draft is the
    # owner's work in progress.
    | [($rel.version_prs // [])[] | select((.kogut | not) and (.draft | not))] as $release_prs
    | [.dependabot_prs[] | select(.ready_to_merge)] as $ready
    | [.dependabot_prs[] | select(cooldown_only)] as $waiting
    | [.dependabot_prs[] | select((.ready_to_merge | not) and (cooldown_only | not))] as $stuck
    | [.kogut_prs[] | select(.needs | IN("review", "owner"))] as $for_owner
    | [.kogut_prs[] | select(.needs | IN("fix-ci", "answer", "refresh"))] as $for_kogut
    | [.kogut_prs[] | select(.needs == "cooldown")] as $kogut_waiting
    | [.kogut_prs[] | select(.needs == "unread")] as $kogut_unread
    # kogut's own issues show as their alerts and majors; these are the owner's.
    | [.tasks[] | select((.auto | not) and .needs == "start")] as $tasks
    | [.tasks[] | select((.auto | not) and .needs == "owner")] as $answered
    | [(.features // [])[] | select(.needs == "owner")] as $plans
    | [(.features // [])[] | select(.needs | IN("plan", "build"))] as $to_build
    | [.other_prs[] | select(.stale)] as $stale
    | [.workflows_disabled[] | select(.action != null)] as $disabled
    | (.url) as $url
    | (.default_branch // "main") as $rel_branch
    | (.name) as $name
    # Today's records, the latest for each PR, since a later run can settle a refusal.
    | [($root.auto_merged // [])[] | select(.repo == $name)] as $records
    | ($records | group_by(.pr) | map(last)) as $auto
    | ($auto | map(select(.outcome == "merged"))) as $auto_merged
    | ($auto | map(select(.outcome != "merged"))) as $auto_refused
    | (.alerts.by_severity // {}) as $s
    | (.alerts.dismissable // []) as $dismissable
    | (.runtime // {}) as $rt
    | [(.secrets.items // [])[] | select(.stale)] as $old_secrets
    | ([(if $rt.phase == "eol" then "past its end of life"
         elif $rt.phase == "maintenance" then "on maintenance" else empty end),
        (if $rt.conflict and $rt.judged then "outside `engines` `\($rt.engines)`" else empty end)] | join(", ")) as $node
    | ([("critical", "high", "medium", "low") as $k | select(($s[$k] // 0) > 0) | "\($s[$k]) \($k)"] | join(", ")) as $alerts
    | [
        line("On hold"; ($root.holds // {})[$name] // "" | ltrimstr("on hold") | ltrimstr(", ") | ltrimstr(" ")),
        line("Auto-merged"; $auto_merged | map("[#\(.pr)](\($url)/pull/\(.pr))") | join(", ")),
        list("Auto-merge refused"; $auto_refused | map("[#\(.pr)](\($url)/pull/\(.pr)): \(.reason // "no reason recorded")")),
        line("Ready to merge"; $ready | map(link + (if .semver == "major" then " (major)" else "" end)) | join(", ")),
        list("Stuck"; $stuck | map("\(link): \(.blockers | join("; "))")),
        line("kogut PRs waiting for you"; $for_owner | links),
        line("kogut PRs with work for kogut"; $for_kogut | links),
        line("kogut PRs not read"; $kogut_unread | links),
        line("Tasks waiting for kogut"; $tasks | links),
        line("Tasks waiting for you"; $answered | links),
        line("Feature plans waiting for you"; $plans | links),
        line("Features waiting for kogut"; $to_build | links),
        list("Other PRs gone stale"; $stale | map("\(link)\(if .draft then " (draft)" else "" end), \(.age_days | floor) days old")),
        list("CI red"; $red | map("[\(.name)](\(.latest_run.url)), \(.failing_streak) in a row"
          + (if (.cause.signature // null) == null then "" else ": \(.cause.kind) (\(.cause.signature))" end))),
        list("Cannot start"; $cannot_start | map("[\(.name)](\(.latest_run.url)), refused \(.streak) in a row since \(.since[0:10])")),
        line("Head not judged"; if .ci_head.overdue == true then
          "CI has given no verdict on the head of \($rel_branch) since \(.ci_head.committed_at[0:16] | sub("T"; " ")) UTC: "
          + (.ci_head.unjudged | map("\(.name) (\(.state))") | join(", ")) + "." else "" end),
        line("Startup failures"; if (.ci_startup.status // "ok") == "unavailable" then "could not be read." else "" end),
        line("Turned off by GitHub"; $disabled | map(.name) | join(", ")),
        line("Alerts"; if $alerts == "" then "" else "[\($alerts)](\(.url)/security/dependabot)" end),
        list("Low alerts Dependabot cannot update, to dismiss or keep"; $dismissable | map(dismissable_alert)),
        line("Hygiene"; .hygiene_issues | join("; ")),
        line("Node"; if $node == "" then "" else "`\($rt.pin)` in `\($rt.file)`, \($node)."
          + (if $rt.active_lts then " Active LTS: \($rt.active_lts)." else "" end) end),
        line("Docs"; if $stale_docs == [] then "" else
          ($stale_docs | map("`\(.path)` states Node \(.majors | map("\(.)") | join(", "))") | join("; "))
          + ", but `\(.docs.pin_file)` pins \(.docs.line)." end),
        line("Docs"; if (.docs.status // "ok") == "unavailable" then "could not be read." else "" end),
        line("Social preview"; if $stale_preview then
          "the image last changed on \(.social_preview.png_at[0:10]), and the page it is rendered from on \(.social_preview.html_at[0:10])." else "" end),
        line("Release"; if $unreleased then $rel | unreleased($url; $rel_branch) else "" end),
        line("Release"; if ($rel.status // "ok") == "unavailable" then "could not be read." else "" end),
        line("Release PRs waiting for you"; $release_prs | links),
        line("Old secrets"; if $old_secrets == [] then "" else
          ($old_secrets | map("`\(.name)`, \(.age_days) days") | join("; "))
          + (if ($old_secrets | length) == 1 then ": old enough that it may have expired."
             else ": old enough that they may have expired." end) end),
        line("Secrets"; if .secrets.status == "unavailable" then "could not be read." else "" end),
        line("In cooldown"; if $waiting == [] then "" else plural($waiting | length; "PR") end),
        line("kogut PRs in cooldown"; $kogut_waiting | map(link
          + (if (.cooldown.unread // []) != [] then " (not every release it locks could be dated)"
             else " until \(.cooldown.until // "" | .[0:10])" end)) | join(", ")),
        line("Merged branches to prune"; (.branches.prunable // []) | length | if . == 0 then "" else tostring end)
      ] as $lines
    | {
        name,
        status: (
          if $red != [] or $cannot_start != [] or (($s.critical // 0) + ($s.high // 0)) > 0 then "red"
          elif ($ready + $stuck + $for_owner + $for_kogut + $tasks + $answered + $plans + $to_build + $stale + $disabled + $old_secrets + $stale_docs + $release_prs + $dismissable) != []
            or .hygiene_issues != [] or $rt.flagged == true or $stale_preview or $unreleased then "yellow"
          else "green" end),
        text: ([if $auto_merged == [] then "*Daily digest: read-only, nothing was changed.*"
                else "*Daily digest: the merges below are all kogut changed.*" end]
          + (if ($lines | map(select(
                 (startswith("**On hold") or startswith("**Auto-merged") or startswith("**In cooldown")
                   or startswith("**kogut PRs in cooldown") or startswith("**kogut PRs not read")
                   or startswith("**Merged branches") or startswith("**Secrets:")
                   or startswith("**Startup failures:") or startswith("**Head not judged:") or . == "**Docs:** could not be read."
                   or . == "**Release:** could not be read."
                   or (startswith("**Node") and $rt.flagged != true)) | not))) == []
             then ["Nothing needs you."] else [] end)
          + $lines | join("\n"))
      }
  end;

. as $root | [.repos[] | report($root)]
