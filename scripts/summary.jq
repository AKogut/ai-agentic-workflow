# The daily summary: one short message about every repository, for the optional
# summary channel. Like digest.jq it renders the output of signals.jq with no
# judgement, and it picks items the way digest.jq does, so the summary and the
# repository reports agree. scripts/digest.sh sends it, after the reports.
#
# Input: what digest.jq reads, signals.jq's output plus holds, {repo: why}, and
# auto_merged, today's records from auto-merge.sh. $reports is digest.jq's
# output, and the summary takes the worst colour among the reports.
# Output: {status, text}, one line per item, each naming its repository, with a
# link. PRs and issues show as numbers, never their titles.
#
# - Waits for you: kogut's PRs for the owner to review or take over, Dependabot
#   PRs ready by the gate, answered tasks and feature plans, and what only the
#   owner can do: replace a token a workflow was refused, rotate an old secret,
#   cut a release for merged work that waits for one, merge a release PR of
#   the owner's own (kogut's are with kogut's PRs, and a draft is still the
#   owner's work in progress), and dismiss or keep a low alert Dependabot
#   cannot update.
# - Red: red workflows on the default branch (Dependabot's own runs aside) and
#   workflows GitHub refuses to start, as in digest.jq, critical and high
#   alerts, and PRs with red checks that the cooldown list does not already show.
# - In cooldown: each PR the cooldown holds and when it is free, earliest first,
#   with whatever else holds it. A kogut PR waiting for what its lockfile locks
#   is here too, since it is not the owner's to review yet.
# - Auto-merged today: what auto-merge.sh merged, or refused, today.
# - On hold, and the repositories that could not be read, with kogut's PRs
#   whose commits, reviews and comments could not be read: until a read
#   succeeds, such a PR is neither kogut's to follow up nor the owner's to
#   review.

def link: "[#\(.number)](\(.url))";
def section($title; $items): if $items == [] then empty else "**\($title)**", ($items[] | "- \(.)") end;
def utc: .[0:16] | sub("T"; " ") + " UTC";
# Where to see what merged since the latest release, as in digest.jq.
def release_url($url; $branch):
  if (.tag // "" | test("^[A-Za-z0-9._-]+$")) then "\($url)/compare/\(.tag)...\($branch)"
  else .url // "\($url)/releases" end;
def red_cause: if (.cause.signature // null) == null then "" else ": \(.cause.kind) (\(.cause.signature))" end;
# A low alert Dependabot cannot update, as digest.jq names it.
def dismissable_alert:
  "[\(.count) low alert\(if .count == 1 then "" else "s" end) for "
  + (if (.package | type) == "string" and (.package | test("^[A-Za-z0-9._@/~-]+$")) then "`\(.package)`" else "a package" end)
  + "](\(.url))"
  + (if (.manifest | type) == "string" and (.manifest | test("^[A-Za-z0-9._@/-]+$")) then " in `\(.manifest)`" else "" end);

. as $root
| [.repos[] | select(.error | not)] as $read
| ($read | map({key: .name, value: .url}) | from_entries) as $urls
| [.repos[].name] as $names

| [$read[] | .name as $n | .url as $u | (.default_branch // "main") as $b
    | ([.kogut_prs[] | select(.needs == "review") | "\($n) \(link): kogut's PR, green, for you to review and merge"]
     + [.kogut_prs[] | select(.needs == "owner") | "\($n) \(link): kogut's PR, past its follow-up limit, so it is yours"]
     + [.dependabot_prs[] | select(.ready_to_merge) | "\($n) \(link): ready to merge"
         + (if .semver == "major" then " (major)" else "" end)
         + (if .auto_merge.eligible == true then ", in the auto-merge tier" else "" end)]
     + [.tasks[] | select((.auto | not) and .needs == "owner") | "\($n) \(link): kogut answered the task, your turn"]
     + [(.features // [])[] | select(.needs == "owner") | "\($n) \(link): a feature plan waits for your approval"]
     + [.ci_failing[] | select(.cause.kind == "credentials")
         | "\($n) [\(.name)](\(.latest_run.url)): a token was refused (\(.cause.signature)), and only you can replace it"]
     + [(.secrets.items // [])[] | select(.stale)
         | "\($n) [\(.name)](\($u)/settings/secrets/actions): a secret \(.age_days) days old, so it may have expired"]
     + [(.release // {}) | select(.flagged == true)
         | if .mechanism == "changesets" then
             "\($n) [\(.count) changeset\(if .count == 1 then "" else "s" end)](\($u)/tree/\($b)/.changeset): waiting for a version PR since \(.oldest_at[0:10])"
           else
             "\($n) [\(.count) change\(if .count == 1 then "" else "s" end) since \(.tag // "the latest release")](\(release_url($u; $b))): not released, the oldest since \(.oldest_at[0:10])"
           end]
     + [(.release.version_prs // [])[] | select((.kogut | not) and (.draft | not))
         | "\($n) \(link): a release PR, for you to review and merge"]
     + [(.alerts.dismissable // [])[]
         | "\($n) \(dismissable_alert): Dependabot cannot update it, so dismiss it or keep it"])[]
  ] as $waits

| [$read[] | .name as $n | .url as $u | (.default_branch // "the default branch") as $b | (.alerts.by_severity // {}) as $s
    | ([.ci_failing[] | select(.path | startswith("dynamic/dependabot/") | not)
         | "\($n) [\(.name)](\(.latest_run.url)): red on \($b), \(.failing_streak) in a row\(red_cause)"]
     + [(.ci_startup.workflows // [])[] | select(.flagged)
         | "\($n) [\(.name)](\(.latest_run.url)): GitHub refuses to start it, \(.streak) in a row since \(.since[0:10])"]
     + [[("critical", "high") as $k | select(($s[$k] // 0) > 0) | "\($s[$k]) \($k)"]
         | select(. != []) | "\($n) [\(join(", ")) alerts](\($u)/security/dependabot)"]
     + [.dependabot_prs[] | select(.checks == "red" and .in_cooldown != true) | "\($n) \(link): Dependabot's PR, checks red"]
     + [.kogut_prs[] | select(.checks == "red" and .needs != "owner") | "\($n) \(link): kogut's PR, checks red"])[]
  ] as $red

| ([$read[] | .name as $n
    | (.dependabot_prs[] | select(.in_cooldown == true)
        | [.blockers[] | select(startswith("younger than") | not)] as $also
        | {at: (.cooldown_ends // "~"),
           text: ("\($n) \(link): \(if .cooldown_ends then "free from \(.cooldown_ends | utc)" else "held until what it carries can be dated" end)"
             + (if $also == [] then "" else "; also \($also | join("; "))" end))}),
      # What could not be dated holds a kogut PR with no end, as in digest.jq.
      (.kogut_prs[] | select(.needs == "cooldown")
        | (if (.cooldown.unread // []) != [] then null else .cooldown.until // null end) as $until
        | {at: ($until // "~"),
           text: ("\($n) \(link): kogut's PR, "
             + (if $until then "free from \($until | utc)" else "held until every release it locks can be dated" end))})]
  | sort_by(.at) | map(.text)) as $cooldown

# Today's records, the latest for each PR, since a later run can settle a refusal.
| ([($root.auto_merged // [])[] | select(.repo | IN($names[]))]
  | group_by([.repo, .pr]) | map(last)
  | map((if $urls[.repo] then "\(.repo) [#\(.pr)](\($urls[.repo])/pull/\(.pr))" else "\(.repo) #\(.pr)" end)
      + (if .outcome == "merged" then ": merged" else ": not merged, \(.reason // "no reason recorded")" end))) as $auto
| ([($root.auto_merged // [])[] | select((.repo | IN($names[])) and .outcome == "merged")] != []) as $changed

| [$names[] as $n | ($root.holds // {})[$n] // empty
    | "\($n): \(ltrimstr("on hold") | ltrimstr(", ") | ltrimstr(" "))"] as $held
| ([.repos[] | select(.error) | "\(.name): could not be read, and its channel says why"]
  + [$read[] | .name as $n | (.kogut_prs // [])[] | select(.needs == "unread")
      | "\($n) \(link): kogut's PR, its commits, reviews and comments could not be read"]) as $unread

| ($names | length) as $count
| {
    status: ([$reports[].status] as $all
      | if any($all[]; . == "red") then "red" elif any($all[]; . == "yellow") then "yellow" else "green" end),
    text: ([
        "*Daily summary of \($count) repositor\(if $count == 1 then "y" else "ies" end)"
          + (if (.generated_at // "") == "" then "" else ", \(.generated_at[0:10])" end)
          + (if $changed then ": the merges below are all kogut changed.*" else ": read-only, nothing was changed.*" end),
        (if $waits == [] and $red == [] then "Nothing waits for you, and nothing is red."
         elif $waits == [] then "Nothing waits for you."
         else empty end),
        section("Could not read"; $unread),
        section("Waits for you"; $waits),
        section("Red"; $red),
        section("In cooldown"; $cooldown),
        section("Auto-merged today"; $auto),
        section("On hold"; $held)
      ] | join("\n"))
  }
