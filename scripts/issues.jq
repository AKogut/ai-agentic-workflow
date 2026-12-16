# The issue policy: given one repository's findings (from signals.jq), the
# open issues the kogut App filed there and the model's diagnoses, decide what
# happens to each issue. scripts/issues.sh carries the plan out; tests/run.sh
# checks it. Included as a module, so it holds definitions only.

# Facts that kogut rewrites on every run, in markdown.
def facts:
  if .kind == "ci" then .facts as $f
    | "- Workflow: `\($f.workflow)` (`\($f.path)`)\n"
    + "- Failed runs in a row on the default branch: \($f.failing_streak) of the last \($f.of_runs)\n"
    + "- Last success: \(if $f.last_success_at then $f.last_success_at[0:10] else "none in the window" end)\n"
    + "- Latest run: [\($f.latest_run.conclusion) on \($f.latest_run.created_at[0:10])](\($f.latest_run.url))"
  elif .kind == "ci-startup" then .facts as $f
    | "- Workflow: `\($f.workflow)` (`\($f.path)`)\n"
    + "- Runs in a row that GitHub refused to start, on any branch: \($f.streak) of the last \($f.of_runs)"
    + " (\($f.branches) branch\(if $f.branches == 1 then "" else "es" end)"
    + (if $f.events != [] then ", from \($f.events | map("`\(.)`") | join(", "))" else "" end) + ")\n"
    + "- Refused since: \($f.since[0:10])\n"
    + "- Last run that started: \(if $f.last_started_at then $f.last_started_at[0:10] else "none in the runs read" end)\n"
    + "- Latest run: [\($f.latest_run.event) on \($f.latest_run.created_at[0:10])](\($f.latest_run.url))\n"
    + "- A run GitHub refuses to start has no jobs and no log, and a retry is refused the same way: the workflow file or the repository's Actions settings has to change."
  elif .kind == "workflow-disabled" then
    "- Workflow: `\(.facts.workflow)` (`\(.facts.path)`)\n- State: `\(.facts.state)`"
  elif .kind == "alerts" then
    (.facts.by_severity | "- Open alerts: \(.critical // 0) critical, \(.high // 0) high, \(.medium // 0) medium, \(.low // 0) low\n")
    + ([.facts.packages[] | "- **\(.package)**: \(.severity), \(.count) alert\(if .count > 1 then "s" else "" end), "
        + (if .patched == [] then "no fixed version yet" else "fixed in \(.patched | join(" / "))" end)
        + " · [worst alert](\(.url))"] | join("\n"))
    + ((.facts.not_possible // []) | group_by(.package)
        | map("\n- Dependabot cannot update **\(.[0].package)** in " + (map("`\(.directory)`") | join(", ")))
        | join(""))
  elif .kind == "hygiene" then [.facts.issues[] | "- \(.)"] | join("\n")
  elif .kind == "major" then [.facts.prs[] | "- #\(.number): \(.versions | join(", "))"] | join("\n")
  elif .kind == "runtime" then .facts as $f
    | "- Pin: `\($f.pin)` in `\($f.file)`\n"
    + "- Node \($f.line): " + (
        if $f.phase == "eol" then "past its end of life since \($f.since)"
        elif $f.phase == "maintenance" then "on maintenance since \($f.since)"
        elif $f.phase == "active" then "Active LTS"
        elif $f.phase == "current" then "Current"
        else "not in the release schedule" end)
    + (if $f.active_lts then "\n- Active LTS: Node \($f.active_lts)" else "" end)
    + (if $f.engines then "\n- `engines.node`: `\($f.engines)`" + (if $f.conflict then ", which the pin does not satisfy" else "" end) else "" end)
  elif .kind == "docs-node" then .facts as $f
    | "- Pin: Node \($f.line) in `\($f.pin_file)`"
    + (if $f.engines then ", `engines.node`: `\($f.engines)`" else "" end) + "\n"
    + ([$f.files[] | "- `\(.path)` states Node \(.majors | map("\(.)") | join(", "))"] | join("\n"))
    + "\n- A Node version the docs state as a requirement must be the pin's line, or, on a line that does not name the pin file, one `engines.node` allows."
  elif .kind == "docs-social-preview" then
    "- `.github/assets/social-preview.html` last changed on \(.facts.html_at[0:10])\n"
    + "- `.github/assets/social-preview.png` last changed on \(.facts.png_at[0:10])\n"
    + "- The image is rendered from the page, so it may show what the page no longer says."
  elif .kind == "release-pending" then .facts as $f
    | "- Changesets waiting for a version PR: \($f.count), the oldest since \($f.oldest_at[0:10])\n"
    + (if $f.packages == [] then "" else
        "- Packages: \($f.packages | map("`\(.package)` \(.bump)") | join(", "))\n" end)
    + (if $f.unread > 0 then "- Changesets whose frontmatter kogut could not read: \($f.unread)\n" else "" end)
    + "- Nothing reaches npm until a version PR (`changeset version` on a branch, titled `chore: version packages`) is merged, "
    + "and merging it publishes these packages, so it is the owner's: kogut may prepare it through `/kogut fix <repo>`, and only the owner merges it."
  elif .kind == "release-unreleased" then .facts as $f
    | "- Latest release: \(if $f.url then "[\($f.tag // "untitled")](\($f.url))" else "`\($f.tag // "untitled")`" end)"
    + (if $f.published_at then ", published on \($f.published_at[0:10])" else "" end) + "\n"
    + "- Commits on the default branch since: \($f.commits_since)\(if $f.partial then ", of which kogut read the first 100" else "" end)\n"
    + "- Of those, the ones a release carries (`feat`, `fix`, `perf` or breaking): \($f.count) ("
    + ($f.by_type | to_entries | map("\(.value) \(.key)") | join(", "))
    + (if $f.breaking > 0 then ", \($f.breaking) breaking" else "" end) + "), the oldest merged on \($f.oldest_at[0:10])\n"
    + "- A release is the owner's: kogut may prepare its changelog or version PR through `/kogut fix <repo>`, and only the owner tags and publishes it."
  elif .kind == "secrets" then
    ([.facts.secrets[] | "- `\(.name)`: last set on \(.updated_at[0:10]), \(.age_days) days ago"] | join("\n"))
    + "\n- GitHub does not say when a secret expires, so this goes by age: from \(.facts.warn_days) days, a token is old enough that it may have expired."
  else "" end;

# The issue body: the model's diagnosis, the facts, a footer, and the key that
# ties the issue to its finding.
def body($diagnosis; $today; $homepage):
  (if ($diagnosis // "" | test("\\S")) then ($diagnosis | sub("\\s+$"; "")) + "\n\n" else "" end)
  + "<!-- kogut-facts -->\n**Facts**, as of \($today):\n" + facts
  + "\n\n---\n<sub>Opened by [kogut](\($homepage)), the maintenance agent for this portfolio. "
  + "It updates this issue on every run and closes it once the finding is gone.</sub>\n"
  + "<!-- kogut-finding: \(.key) -->";

# The diagnosis already in an issue body: everything above the facts.
def diagnosis:
  if contains("<!-- kogut-facts -->") then split("<!-- kogut-facts -->")[0] | sub("\\s+$"; "") else "" end;

# The comment an issue is closed with, from its key.
def closing($today):
  (.key | index(":")) as $i
  | (if $i then .key[:$i] else .key end) as $kind
  | (if $i then .key[$i + 1:] else "" end) as $what
  | "On \($today) kogut no longer reports this: "
  + (if .key | startswith("ci:startup:") then "`\(.key[11:])` starts again."
     elif .key == "docs:node" then "the docs state no Node version that the pin and `engines` disagree with."
     elif .key == "docs:social-preview" then "the social preview is as new as the page it is rendered from."
     elif $kind == "ci" then "`\($what)` is no longer failing on the default branch."
     elif $kind == "workflow-disabled" then "`\($what)` is enabled again."
     elif $kind == "alerts" then "no critical or high Dependabot alert is open, and no medium one Dependabot cannot update."
     elif $kind == "hygiene" then "no hygiene gaps are left."
     elif $kind == "major" then "no open Dependabot PR takes `\($what)` to a new major."
     elif $kind == "runtime" then "the Node pin is no longer past its end of life or outside `engines`."
     elif $kind == "secrets" then "no secret is old enough that it may have expired."
     elif .key == "release:pending" then "the changesets that waited for a version PR are released."
     elif .key == "release:unreleased" then "the changes that waited for a release are released."
     else "the finding is gone." end)
  + " Closing.";

# Whether a setting the hygiene finding is judged from could not be read: the
# gap it would show is missing from the list then, not gone. GitHub leaves the
# two merge settings out (null) for a reader that may not see them.
def hygiene_unread:
  .required_checks_unread == true or .dependabot_alerts == "unavailable"
  or .dependabot_config == null or .auto_merge == null or .delete_branch_on_merge == null;

# $d: the repository's digest; $issues: [{number, title, url, body, key}] for
# open issues the App filed with the kogut label; $texts: {slug: diagnosis}.
# One step per finding and per orphaned issue:
#   open    a finding without an issue: `auto`, or the model wrote a diagnosis
#   update  the issue would read differently: new facts, title or diagnosis
#   keep    the issue already reads as it should
#   skip    a major the model wrote nothing about
#   close   an issue whose finding is gone. A runtime, docs or release finding
#           kogut could not judge this run, or a secrets, alerts, startup or
#           social preview finding when what it rests on could not be read in
#           full (for alerts, the alerts, or Dependabot's runs while a medium
#           alert is open), is not gone, so its issue is kept. Neither are the
#           hygiene gaps while a setting they come from is unread, or a release
#           finding whose work still waits while a version PR is open: the PR
#           can still be closed unmerged. A release finding in a repository
#           policy.release_ignore names is closed, and its comment says why.
def plan($d; $issues; $texts; $today; $home):
  [ ($d.findings[] as $f
      | ([$issues[] | select(.key == $f.key)][0]) as $i
      | ($texts[$f.slug] // null) as $t
      | if $i then
          ($f | body($t // ($i.body | diagnosis); $today; $home)) as $b
          | if $b == $i.body and $f.title == $i.title
            then {action: "keep", number: $i.number, title: $i.title, url: $i.url}
            else {action: "update", number: $i.number, title: $f.title, body: $b, url: $i.url, slug: $f.slug, text: ($t != null)} end
        elif $f.auto or $t != null then
          {action: "open", title: $f.title, body: ($f | body($t; $today; $home)), key: $f.key, slug: $f.slug, text: ($t != null)}
        else {action: "skip", title: $f.title, key: $f.key, slug: $f.slug} end),
    ($issues[] | select(.key != null) | . as $i
      | select([$d.findings[].key] | index($i.key) | not)
      | if (.key == "runtime:node" and ($d.runtime.judged | not))
          or (.key == "secrets:age" and $d.secrets.status != "ok")
          or (.key == "alerts" and $d.hygiene.dependabot_alerts == "unavailable")
          or (.key == "hygiene" and ($d.hygiene | hygiene_unread))
          or (.key == "alerts" and ($d.alerts.by_severity.medium // 0) > 0
              and ($d.alerts.not_possible_status // "ok") != "ok")
          or ((.key | startswith("ci:startup:")) and ($d.ci_startup.status // "unavailable") != "ok")
          or (.key == "docs:node" and ($d.docs.judged | not))
          or (.key == "docs:social-preview" and ($d.social_preview.status // "unavailable") != "ok")
          or ((.key | startswith("release:")) and (($d.release.judged // false) | not))
          or (((.key == "release:pending" and $d.release.mechanism == "changesets")
                or (.key == "release:unreleased" and $d.release.mechanism == "release"))
              and $d.release.waiting and $d.release.version_prs != [])
        then {action: "keep", number, title, url}
        elif (.key | startswith("release:")) and $d.release.status == "ignored" then
          {action: "close", number, title, url,
           comment: "On \($today) kogut no longer reports this: `policy.release_ignore` names this repository, so kogut does not watch its releases. Closing."}
        else {action: "close", number, title, url, comment: closing($today)} end)
  ];
