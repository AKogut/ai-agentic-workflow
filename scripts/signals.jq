include "feature" {search: "./"};

# Turns the raw snapshot (.kogut/state.json) into the signals digest: per
# repository, only what needs attention. Every rule that needs no judgement
# lives here rather than in the prompt, so no PR body can argue with it.

# Ages are measured from KOGUT_NOW when it is set (the tests pin the clock with
# it), otherwise from the current time.
def now_ts: if $ENV.KOGUT_NOW then $ENV.KOGUT_NOW | fromdateiso8601 else now end;
def days_since: (now_ts - fromdateiso8601) / 86400 | floor;

def ok_result: IN("SUCCESS", "SKIPPED", "NEUTRAL");
def bad_result: IN("FAILURE", "TIMED_OUT", "CANCELLED", "ERROR", "ACTION_REQUIRED", "STARTUP_FAILURE", "STALE");

# One entry per check on a PR, whether it came from Actions or a commit status.
# A check run still in progress has an empty conclusion. `workflow` is the name
# of the Actions workflow that ran it, which a commit status has none of.
def checks:
  [.statusCheckRollup[]? | {
    name: (.name // .context),
    result: ((.conclusion // "") as $c | if $c != "" then $c else (.state // "PENDING") end | ascii_upcase),
    url: (.detailsUrl // .targetUrl),
    at: (.completedAt // .startedAt),
    workflow: .workflowName
  }];

def checks_state($checks):
  if ($checks | length) == 0 then "none"
  elif any($checks[]; .result | bad_result) then "red"
  elif all($checks[]; .result | ok_result) then "green"
  else "pending" end;

def failing($checks): [$checks[] | select(.result | bad_result) | {name, url}];

# How far a version change reaches. Below 1.0 the first non-zero part is the
# major, as in npm's caret ranges: 0.223 → 0.300 and 0.0.3 → 0.0.4 can break
# like 2.x → 3.0 does.
def semver_change($from; $to):
  ($from | split(".")) as $f | ($to | split(".")) as $t
  | ($f[1] // "0") as $fm | ($f[2] // "0") as $fp
  | if $f[0] != $t[0] then "major"
    elif $f[0] == "0" and $fm != ($t[1] // "0") then "major"
    elif $f[0] == "0" and $fm == "0" and $fp != ($t[2] // "0") then "major"
    elif $fm != ($t[1] // "0") then "minor"
    else "patch" end;

def semver_rank: {patch: 1, minor: 2, major: 3}[.] // 0;

# A version starts with a digit, after an optional v, and a commit or an image
# digest is no version even when it does: 4e16a98 to 931db63 says nothing about
# how far the change reaches.
def a_version: test("^v?[0-9]") and (test("^[0-9a-f]{7,64}$") | not);

# "bump x from 1.2.3 to 2.0.0" → {package, from, to, semver}. Null for group
# PRs, whose title carries no versions.
def bump:
  [.title | capture("[Bb]ump (?<package>[^ ]+) from v?(?<from>[0-9][^ ]*) to v?(?<to>[0-9][^ ]*)")] | first
  | if . == null or ((.from | a_version) and (.to | a_version) | not) then null
    else . + {semver: semver_change(.from; .to)} end;

# Dependabot names each update of a group PR in its body, in a table at the top
# ("| [name](url) | `1.2.3` | `1.3.0` |") and in an "Updates `name` from 1.2.3
# to 1.3.0" line. A long body is cut short, so some updates are only in the
# table. One line yields at most one row, with its versions as written.
def body_rows:
  splits("\r?\n")
  | [capture("^Updates `(?<package>[^`]+)` from `?(?<from>[^ `]+)`? to `?(?<to>[^ `]+)`?$"),
     capture("^\\| \\[(?<package>[^\\]]+)\\]\\([^)]*\\) \\| `(?<from>[^`]*)` \\| `(?<to>[^`]*)` \\|$")]
  | first // empty;

# The rows whose two versions can be compared, without their v.
def body_updates:
  body_rows | select((.from | a_version) and (.to | a_version))
  | .from |= ltrimstr("v") | .to |= ltrimstr("v");

def distinct: reduce .[] as $x ([]; if index([$x]) then . else . + [$x] end);

# The body also quotes upstream release notes, so a line from there can add an
# update but never hide one, and the PR is rated by its riskiest update.
def updates:
  [.body // "" | body_updates] | distinct | map(. + {semver: semver_change(.from; .to)});

# Why a group's reach is not known, or null: a row whose versions cannot be
# compared, such as an action taken from one commit to another, or fewer updates
# read than the title's "with 3 updates". Without this the group was rated by
# the rows that could be read, so a commit of any code passed as part of a
# patch. A package counts once, as in the title, however many directories list
# it. A quoted line can only add a reason here, never take one away. The text
# carries numbers alone, because a blocker goes to a channel.
def unread_rows:
  if bump != null then null
  else
    ([.body // "" | body_rows | select((.from | a_version) and (.to | a_version) | not) | .package] | unique) as $unread
    | ([updates[].package] | unique) as $read
    | ([.title | capture("\\bgroup\\b.* with (?<n>[0-9]+) updates?\\b") | .n | tonumber] | first // 0) as $said
    | ([$said, ($read + $unread | unique | length)] | max) as $all
    | (($read - $unread) | length) as $good
    | if $good >= $all then null
      else "the versions of \($all - $good) of the group's \($all) update\(if $all == 1 then "" else "s" end) could not be read" end
  end;

# The part of a Dependabot body that Dependabot writes itself: everything before
# the first <details>, where the quoted release notes, changelogs and commits
# begin.
def own_text: .body // "" | .[:(index("<details>") // length)];

# The updates Dependabot itself names: the title, and in its own text the table
# and the first "Updates" line. A fix is read only from these, since a quoted
# line could otherwise claim one. Later "Updates" lines sit between quoted
# blocks and are left out, which can miss a fix but never invent one.
def own_updates: [(bump // empty | {package, from, to}), (own_text | body_updates)] | distinct;

# "bump node from `6bd9ab4` to `454d0b0`": Dependabot moved an image to a new
# digest of the same tag, as flakemetry #593 took node:26-alpine. The title
# names two digests and no version, so the PR says what changed only in the
# compatibility badge Dependabot writes in its own text: a docker update whose
# previous and new versions are the one tag. That rebuild is no major, and can
# be a new release within the tag's line, so it ranks as `digest`, below a
# major and apart from a patch. An action or a submodule taken from one commit
# to another has the same title and no such badge, and stays unread: that SHA
# can be any code. Only a tag of plain characters counts.
def digest_bump:
  ([.title | capture("[Bb]ump (?<package>[^ ]+) from `(?<from>[0-9a-f]{7,64})` to `(?<to>[0-9a-f]{7,64})`( in [^ ]+)?$")] | first) as $t
  | ([own_text | capture("compatibility_score\\?dependency-name=(?<name>[^&)\\s]+)&package-manager=docker&previous-version=(?<prev>[^&)\\s]+)&new-version=(?<new>[^&)\\s]+)\\)")] | first) as $b
  | if $t == null or $b == null then null
    elif ($b.name == $t.package or $b.name == ($t.package | @uri)) and $b.prev == $b.new
      and ($b.new | test("^[A-Za-z0-9][A-Za-z0-9._-]*$"))
    then {package: $t.package, from: $t.from, to: $t.to, tag: $b.new}
    else null end;

# The npm scopes ("@opentelemetry") a PR takes to a new major. @types is none,
# as in lockstep_family below: two of its packages that go to a new major are
# two upgrades.
def major_scopes:
  [(.bump // empty), .updates[] | select(.semver == "major") | .package
    | select(startswith("@") and (startswith("@types/") | not)) | split("/")[0]] | unique;

# The updates a PR carries: the one its title names, or the ones a group lists.
# Any other "Updates" line in the body of a PR whose title names its update
# comes from quoted release notes.
def carried: if .bump then [.bump] else .updates end;

# The family a package is released with: its npm scope, where a bare name and
# its own scope are one family (vitest and @vitest/coverage-v8, which pins
# vitest as an exact peer). @types/* has none, since DefinitelyTyped publishes
# each package on its own and two of them can reach one version by chance. Only
# a name npm would publish has one, and split_lockstep takes only a plain
# version, so a blocker that names packages carries no other text into a report.
# The actions of one repository are released with it, so in a PR that updates
# actions ($actions) the family is the repository: github/codeql-action for its
# /init and its /analyze. An image's name has slashes too, and ghcr.io/x/a says
# nothing about ghcr.io/x/b, so only such a PR is read this way.
def lockstep_family($actions):
  if $actions then ([capture("^(?<repo>[A-Za-z0-9_-]+/[A-Za-z0-9._-]+)(/[A-Za-z0-9._/-]+)?$")] | first | .repo)
  elif startswith("@types/") then null
  elif test("^@[a-z0-9][a-z0-9._~-]*/[a-z0-9][a-z0-9._~-]*$") then .[1:] | split("/")[0]
  elif test("^[a-z0-9][a-z0-9._~-]*$") then .
  else null end;

def and_list: if length > 1 then (.[:-1] | join(", ")) + " and " + .[-1] else join("") end;

def severity_rank: {critical: 4, high: 3, medium: 2, low: 1}[. // ""] // 0;

# A version as a key that sorts like the version, four-part Ruby versions
# included. A pre-release sorts below its release.
def version_key:
  ltrimstr("v") | split("+")[0] | split("-") as $parts
  | ($parts[0] | split(".") | map(tonumber? // 0)) as $n
  | ($n + [0, 0, 0, 0, 0, 0])[:6] + [if ($parts | length) > 1 then 0 else 1 end];

# GitHub writes an alert's vulnerable range as comparators joined by commas:
# "< 1.1.16", ">= 2.0.0, < 2.1.5". A range that cannot be read contains
# nothing, so an alert without one never counts as fixed.
def in_range($range):
  version_key as $v
  | ($range // "" | split(",") | map(gsub("^\\s+|\\s+$"; "")
      | [capture("^(?<op><=|>=|<|>|=)?\\s*v?(?<ver>[0-9][^ ]*)$")] | first)) as $cmp
  | ($cmp | length) > 0 and all($cmp[];
      . != null and ((.ver | version_key) as $b
        | {"<": ($v < $b), "<=": ($v <= $b), ">": ($v > $b), ">=": ($v >= $b), "=": ($v == $b)}[.op // "="]));

# The directory of an alert's manifest, as Dependabot names it: "/" for
# package-lock.json, "/app" for app/Gemfile.lock.
def manifest_dir: if . == null then null else "/" + (split("/")[:-1] | join("/")) end;

# The directory a Dependabot PR updates. The title names any directory but the
# root ("bump x from 1.0 to 1.1 in /app"), and a group's body names its one
# directory. A group across several directories has none, so on its own it
# fixes no alert.
def pr_directory:
  if .title | test("across [0-9]+ directories") then null
  else ([.title | capture(" in (?<d>/[^ ]*)( |$)")] | first | .d)
    // ([own_text | capture("updates? in the (?<d>/[^ ]*) directory")] | first | .d)
    // "/"
    | if . == "/" then . else rtrimstr("/") end
  end;

# Whether one of the updates takes an alert's package from inside its vulnerable
# range to outside it.
def moved_out($a; $updates):
  any($updates[]; .package == $a.package
    and (.from | in_range($a.vulnerable)) and (.to | in_range($a.vulnerable) | not));

# The open alerts a PR fixes, per package, with their numbers: one of its
# updates moves the package out of the vulnerable range, in the alert's directory.
def fixed_alerts($dir; $updates; $alerts):
  [$alerts[] | . as $a
    | select($dir != null and ($a.manifest | manifest_dir) == $dir and moved_out($a; $updates))]
  | group_by(.package)
  | map({package: .[0].package, severity: (max_by(.severity | severity_rank) | .severity), count: length,
         alerts: (map(.number) | sort)})
  | sort_by(-(.severity | severity_rank), .package);

# What Dependabot said about the alert: the entries of $not_possible (from
# collect.sh) for the alert's package in the alert's directory, from a run made
# at or after the alert was raised. An older word was about an earlier alert,
# such as mobile's glob in /app from November, and says nothing about this one,
# and an alert whose date is unknown, as in a snapshot from before it was read,
# matches none.
def not_possible_word($a; $not_possible):
  ($a.manifest | manifest_dir) as $dir
  | if $dir == null or ($a.created_at | type) != "string" then []
    else [$not_possible[] | select(.package == $a.package and .directory == $dir
        and ((.run.at // "") | type) == "string" and (.run.at // "") >= $a.created_at)]
    end;

# Whether Dependabot said it cannot make a security update for the alert.
def not_possible($a; $not_possible): not_possible_word($a; $not_possible) != [];

# Whether Dependabot's word on the open alerts was read in full: "partial" also
# when the runs read do not reach back to an open alert (`oldest_run_at`, which
# collect.sh records when older runs may exist), since what Dependabot said of
# it may be in one of those. A snapshot from before oldest_run_at keeps the
# status collect.sh gave.
def not_possible_status($alerts):
  . as $u
  | if $u.status == "ok" and $u.oldest_run_at != null
      and any($alerts[]; (.created_at // "") < $u.oldest_run_at) then "partial"
    else $u.status end;

# The packages with an alert that no open Dependabot PR fixes and kogut takes
# on: a critical or high one, and a medium one whose security update Dependabot
# said it cannot make (decided by the owner on 2026-12-14), so a fix for them
# has to come from kogut. A low alert stays with the owner. The input is the
# Dependabot PRs as dependabot_pr judged them, and an alert is covered only when
# its number is in one of their fixes[], so one rule decides both this and the
# cooldown. A PR that only names a package, moves it within the vulnerable range
# or updates another directory covers nothing, and neither does a group across
# several directories, which names no directory. An alert without a number is
# never covered.
def uncovered_packages($alerts; $not_possible):
  [.[].fixes[].alerts[] | select(. != null)] as $fixed
  | [$alerts[] | select((.severity | IN("critical", "high"))
        or (.severity == "medium" and not_possible(.; $not_possible)))
      | select(.number | IN($fixed[]) | not) | .package]
  | unique;

# The low alerts kogut may propose to dismiss: each package in each manifest
# whose open alerts are all low, that Dependabot said it cannot update in that
# directory, and that no open Dependabot PR fixes. dismiss-alert.sh dismisses a
# package's alerts in a manifest together, so a manifest that also has a worse
# alert for it is left out: that one is kogut's to fix, or the owner's. Like
# uncovered_packages, the input is the Dependabot PRs as dependabot_pr judged
# them. A dismissal is the owner's word: a sweep only proposes it.
def dismissable_alerts($alerts; $not_possible):
  [.[].fixes[].alerts[] | select(. != null)] as $fixed
  | [$alerts[] | select(.manifest != null)]
  | group_by([.package, .manifest])
  | map(select(all(.[]; .severity == "low") and all(.[]; not_possible(.; $not_possible))
        and all(.[]; .number | IN($fixed[]) | not))
      | {package: .[0].package, manifest: .[0].manifest, count: length,
         alerts: (map(.number) | sort), url: (min_by(.number) | .url)})
  | sort_by(.package, .manifest);

# The metadata Dependabot writes at the end of its commit message:
#   ---
#   updated-dependencies:
#   - dependency-name: x
#     dependency-type: direct:development
#     update-type: version-update:semver-patch
#   ...
#   Signed-off-by: dependabot[bot] <support@github.com>
# Returns the entries, or null unless the message has exactly one such block, at
# its end, holding nothing but the fields Dependabot writes. So text quoted
# higher up cannot add to it or pass for it, and a format kogut does not know
# reads as nothing.
def commit_metadata:
  (. // "" | split("\n") | map(rtrimstr("\r"))) as $l
  | [$l | to_entries[] | select(.value == "updated-dependencies:") | .key] as $at
  | if $at == [] or $l[$at[0] - 1] != "---" then null
    else
      ([$l | to_entries[] | select(.key > $at[0] and .value == "...") | .key] | first) as $end
      | if $end == null or any($l[$end + 1:][]; (test("^\\s*$") or startswith("Signed-off-by: ")) | not) then null
        else
          reduce $l[$at[0] + 1:$end][] as $line ([];
            if . == null then null else
              ([$line | capture("^(?<lead>- |  )(?<key>dependency-name|dependency-version|dependency-type|update-type|dependency-group): (?<value>.*)$")] | first) as $c
              | if $c == null then null
                elif $c.lead == "- " and $c.key == "dependency-name" then . + [{($c.key): $c.value}]
                elif $c.lead == "  " and length > 0 then .[-1] += {($c.key): $c.value}
                else null end
            end)
          | if . == [] then null else . end
        end
    end;

# The cooldown of a Dependabot PR. It guards against a hostile release, which is
# usually caught and pulled within days, so it counts from when what the PR
# carries came out. Dependabot takes an open PR to a newer release in place, so a
# PR opened long ago can carry one from this morning. 15 of the latest 60 or so
# PRs of each repository were moved like that by 16 Dec 2026. None of them to a
# release under three days old, but nothing here would have held one back.
# collect.sh dates every release an npm PR newly locks (`new_releases`), the
# transitive ones included, so the clock (`since`) starts at the latest of these
# (`basis` says which):
#   created  the PR was opened after its youngest release came out
#   release  the youngest release the PR newly locks
#   head     something could not be dated (an action, an image, a failed read),
#            and the head commit, which a newer version would have moved, is
#            younger than the PR. A rebase moves it too and starts the clock
#            again, which only a PR whose releases are dated is spared.
# With something undated and no date for the head either, nothing says how old
# it is, so `since` and `until` are null and it is held until a read succeeds. A
# snapshot from before collect.sh dated Dependabot's PRs goes by the PR's age, as
# it did then.
# A fix for an alert at cooldown_skip_severity or worse lifts the cooldown for
# the packages that fix it ($lifted): there the known vulnerability is the
# greater risk. The rest of a group has no such reason to skip it, so it must be
# old enough on its own: by its release dates alone, which do not make the fix
# wait for the PR's age, or by the clock above when they are not all known.
# $packages are the ones the PR names.
def dependabot_cooldown($p; $packages; $lifted):
  def ts: if type == "string" then (try fromdateiso8601 catch null) else null end;
  .new_releases as $n
  | ($p.cooldown_days | if type == "number" then . else null end) as $days
  | (.createdAt | ts) as $created
  | (.head_committed_at | ts) as $head
  | [$n.recent[]? | . + {ts: (.published_at | ts)}] as $recent
  | (($n.unread // []) + [$recent[] | select(.ts == null) | "\(.name)@\(.version) has no publish date kogut can read"]) as $unread
  | ($n != null and $unread == [] and ($n.lockfiles // []) != []) as $dated
  | ($n.youngest // null | if . != null then . + {ts: (.published_at | ts)} else null end
      | if .ts == null then null else . end) as $youngest
  | ($lifted != [] and ($n == null or ($packages - $lifted) == [])) as $free
  | ([{basis: "created", ts: $created}]
      + (if $youngest != null then [{basis: "release", ts: $youngest.ts, release: ($youngest | {name, version})}] else [] end)
      + (if $n != null and ($dated | not) then [{basis: "head", ts: $head}] else [] end)) as $clocks
  | (if any($clocks[]; .ts == null) then {basis: null, ts: null}
     else reduce $clocks[1:][] as $c ($clocks[0]; if $c.ts > .ts then $c else . end) end) as $full
  # What the gate waits for: the whole PR, or without the packages of the fix.
  | (if $lifted == [] or ($dated | not) then $full
     else [$recent[] | select(.name | IN($lifted[]) | not)] | max_by(.ts)
       | if . == null then null else {basis: "release", ts, release: {name, version}} end
     end) as $gate
  | (if $free or $days == null or $gate == null then false
     else $gate.ts == null or now_ts - $gate.ts < $days * 86400 end) as $held
  | {
      # The whole PR's clock, which auto_merge_rule goes by: a fix waits there.
      since: ($full.ts | if . then todate else null end),
      basis: $full.basis,
      release: ($full.release // null),
      lifted: $lifted,
      unread: $unread,
      held: $held,
      held_by: (if $held then $gate | {basis, release: (.release // null), since: (.ts | if . then todate else null end)} else null end),
      until: (if $held and $gate.ts != null then $gate.ts + $days * 86400 | todate else null end)
    };

# The words for what a clock started at, when it is not the day the PR was
# opened. A package's name comes from npm's registry, where releases.sh looked
# it up, so it carries no other text into a channel.
def clock_text:
  if .basis == "release" then "\(.release.name) \(.release.version) came out on \(.since[0:10])"
  elif .basis == "head" then "not all it carries could be dated, and its head is from \(.since[0:10])"
  elif .basis == null then "neither what it carries nor its head could be dated"
  else null end;

# The merge gate. A PR is ready only when nothing below applies; the model may
# hold a ready PR back, but never merges past a blocker. split_majors and
# split_lockstep add the blockers that need the other PRs, and ready_to_merge
# is set after them. The cooldown is the rule above; without
# cooldown_skip_severity no fix lifts it.
def dependabot_pr($required; $alerts; $p):
  checks as $c
  | checks_state($c) as $state
  | (.createdAt | days_since) as $age
  | bump as $bump
  | updates as $updates
  | digest_bump as $digest
  | (([($bump // empty), $updates[] | .semver] | max_by(semver_rank))
      // (if $digest != null then "digest" else null end)) as $semver
  | pr_directory as $dir
  | fixed_alerts($dir; own_updates; $alerts) as $fixes
  | ($p.cooldown_skip_severity | severity_rank) as $skip
  | ({bump: $bump, updates: $updates} | [carried[].package] | unique) as $packages
  | dependabot_cooldown($p; $packages; [$fixes[] | select($skip > 0 and (.severity | severity_rank) >= $skip) | .package]) as $cooldown
  | {
      number, title, url,
      branch: .headRefName,
      # The commit the gate judged; a merge must land exactly this one.
      head: .headRefOid,
      age_days: $age,
      # Read by the auto-merge rule below.
      head_commit: {authors: (.head_authors // []), updates: (.head_message | commit_metadata)},
      # A run started on the branch has the repository's secrets, which
      # Dependabot's own runs do not, so it waits for the cooldown like a merge.
      in_cooldown: $cooldown.held,
      # When the cooldown ends, while it holds the PR back; null then when
      # nothing says how old the PR's content is.
      cooldown_ends: $cooldown.until,
      cooldown: $cooldown,
      bump: $bump,
      # An image moved to a new digest of the same tag, whose semver is `digest`.
      digest: $digest,
      updates: $updates,
      semver: $semver,
      directory: $dir,
      fixes: $fixes,
      checks: $state,
      failing: failing($c),
      mergeable,
      blockers: [
        (if $state != "green" then "checks are \($state)" else empty end),
        (if ($required | length) == 0 then "no required checks on the default branch" else empty end),
        (if $state == "green" then
          ($required[] as $name
            | select([$c[] | select(.name == $name) | .result | ok_result] | any | not)
            | "required check '\($name)' did not run")
        else empty end),
        (if .mergeable != "MERGEABLE" then "mergeable: \(.mergeable)" else empty end),
        # A ruleset that wants branches up to date refuses a PR that is behind,
        # and Dependabot rebases on its own only when its PR conflicts.
        (if .mergeStateStatus == "BEHIND" then
          "behind the default branch: the ruleset wants it up to date, and Dependabot rebases only on conflicts"
        else empty end),
        (if .isDraft then "draft" else empty end),
        (if $cooldown.held then "younger than the \($p.cooldown_days)-day cooldown"
          + ($cooldown.held_by | clock_text | if . then ": \(.)" else "" end) else empty end),
        (if $semver == null then "no versions in the title or the body"
         elif $digest == null then (unread_rows // empty) else empty end)
      ]
    };

# Whether two PRs, or the updates they carry, can be about one lockfile: they
# name the same directory, or one is a group across several, which names none
# and so may be about any of them.
def same_directory($a; $b): $a.directory == $b.directory or $a.directory == null or $b.directory == null;

# Majors that one npm scope takes across several PRs (@opentelemetry/core in
# one, its exporters in another) are one upgrade. Merged one at a time they
# leave the scope on two majors, so none of the PRs is ready on its own. In two
# directories they are two upgrades, each whole in its own lockfile.
def split_majors:
  (map({number, directory, scopes: major_scopes})) as $s
  | map(. as $pr
      | ($s[] | select(.number == $pr.number) | .scopes) as $mine
      | [$s[] | select(.number != $pr.number and same_directory(.; $pr) and any(.scopes[]; IN($mine[]))) | .number] as $with
      | .belongs_with = $with
      | if $with == [] then . else
          .blockers += ["major split across PRs: take it together with \($with | map("#\(.)") | join(", "))"]
        end);

# One release of a family split across PRs, at any semver: Dependabot took
# vitest to 5.1.2 in one group and @vitest/coverage-v8 to 5.1.2 in another
# (flakemetry #588 and #590), so either PR alone locks a pair that does not
# match. Two PRs are split when each takes members of one family to one
# version, in one directory, and not the same members: a group with both
# halves is whole, the same update twice is no split, and another version is
# another release. A group across several directories names none, so it may
# be the other half in any of them. A release split_majors already ties to
# every one of those PRs gets no second blocker that says the same.
def split_lockstep:
  ([.[] | . as $pr
     | (($pr.branch // "") | startswith("dependabot/github_actions/")) as $actions
     | carried[]
     | (.package | lockstep_family($actions)) as $f
     | select($f != null and (.to | test("^[0-9][0-9A-Za-z.+-]*$")))
     | {number: $pr.number, directory: $pr.directory, family: $f, to, package}]
   | group_by([.number, .family, .to])
   | map(.[0] + {packages: (map(.package) | unique)} | del(.package))) as $sets
  | map(. as $pr
      | [$sets[] | select(.number == $pr.number) | . as $x
          | [$sets[] | select(.number != $x.number and .family == $x.family and .to == $x.to
              and .packages != $x.packages and same_directory(.; $x))] as $o
          | select(any($o[]; .number | IN(($pr.belongs_with // [])[]) | not))
          | {to: $x.to, packages: ([$x.packages[], $o[].packages[]] | unique), with: ($o | map(.number) | unique)}] as $splits
      | .moves_with = ([$splits[].with[]] | unique)
      | .blockers += [$splits[]
          | "lockstep update split across PRs (\(.packages | and_list) to \(.to)): take it together with \(.with | map("#\(.)") | join(", "))"]);

# The same update in several repositories: one package taken to one version by
# Dependabot PRs in more than one of them. Its release notes are the same
# everywhere, so the model reads and judges them once, and each repository's
# merge is still a call of its own. It is a reporting aid and never a reason to
# merge: every PR keeps the gate's verdict on it alone. Each PR counts the
# updates it carries. `from` and `semver` are this update's in the PR, and
# `pr_semver` is the PR's riskiest change, which decides --major. The input is
# the digest's repositories.
def shared_updates:
  [.[] | select(.error == null) | .name as $repo | .dependabot_prs[] | . as $pr
    | carried[]
    | {package, to,
       pr: (($pr | {repo: $repo, number, title, url, directory}) + {from, semver}
         + ($pr | {pr_semver: .semver, ready_to_merge, blockers, in_cooldown, cooldown_ends}))}]
  | group_by([.package, .to])
  | map(select(map(.pr.repo) | unique | length > 1)
      | {package: .[0].package, to: .[0].to,
         repos: (map(.pr.repo) | unique),
         prs: (map(.pr) | unique_by([.repo, .number]))})
  | sort_by(.package, (.to | version_key));

# GitHub names the same App three ways: "app/<slug>" for a PR's author,
# "<slug>[bot]" for a commit's and "<slug>" for a comment's.
def is_app($app): IN($app, "\($app)[bot]", "app/\($app)");

# Whether kogut may merge a PR with nobody watching: the one tier the owner agreed
# to on 2026-11-03. A patch to a dev dependency, by the title and by Dependabot's
# own metadata, from a head commit only Dependabot wrote, past the full cooldown,
# onto a default branch that is not red and whose head CI has judged. Every
# reason not to is listed, and whatever cannot be read counts as a reason. A fix
# for a high alert skips the cooldown in the gate but not here: the cooldown is
# the only guard this tier has against a hostile release, because nobody reads
# the prompt. $red names the red workflows of the default branch, without
# Dependabot's own runs, and $head is what head_verdicts says of its head.
def auto_merge_rule($p; $red; $head):
  (.head_commit.updates) as $u
  | (.cooldown.since | if . then days_since else -1 end) as $age
  | ($p.cooldown_days | if type == "number" then . else null end) as $cooldown
  | ($cooldown != null and $age >= $cooldown) as $old_enough
  | ((.blockers // []) | map(select(startswith("younger than") | not))) as $others
  | [
      (if ($p.auto_merge | if type == "object" then .enabled else null end) != true then "auto-merge is off" else empty end),
      (if $red != [] then "the default branch is red: \($red | join(", "))" else empty end),
      (if $head != null and $head.sha == null then "the default branch's head could not be read" else empty end),
      (($head.unjudged // []) | if . == [] then empty
        else "the default branch's head has no CI verdict yet: \(map("\(.name) (\(.state))") | join(", "))" end),
      (if .ready_to_merge == true then empty
       elif $others != [] then "not ready: \($others | join("; "))"
       elif $old_enough then "not ready"
       else empty end),
      (if .semver != "patch" then "a \(.semver // "unknown") update, not a patch" else empty end),
      (if .title // "" | test("^[A-Za-z]+\\(deps-dev\\):") then empty else "the title does not say deps-dev" end),
      (if $u == null then "the head commit's Dependabot metadata cannot be read"
       else
         (if all($u[]; .["dependency-type"] == "direct:development") then empty
          else "the metadata names a dependency that is not direct:development" end),
         (if all($u[]; .["update-type"] == "version-update:semver-patch") then empty
          else "the metadata does not call every update a semver patch" end)
       end),
      (if (.head_commit.authors | length) > 0 and all(.head_commit.authors[]; is_app("dependabot")) then empty
       else "the head commit is not only Dependabot's" end),
      (if $old_enough then empty
       else (.cooldown | clock_text | if . then "\(.)" else "\($age) day\(if $age == 1 then "" else "s" end) old" end)
         + ", and this tier waits the full \($cooldown // "unknown")-day cooldown" end),
      (if (.belongs_with // []) == [] then empty
       else "belongs with \(.belongs_with | map("#\(.)") | join(", "))" end)
    ] as $why
  | {eligible: ($why == []), why: $why};

# The causes of a failed Pages deploy, which only a fresh run can clear (see
# ci_action below).
def fresh_run_only: ["pages-artifact-missing", "pages-artifact-duplicate"];

# The failed Actions runs on a PR's head, each with why a retry must not take
# it (`held`), or null. A retry of the failed jobs runs every job that depends
# on them as well, so in a workflow that deploys to Pages it uploads a second
# `github-pages` artifact, which actions/deploy-pages refuses: such a run is
# held, as it is on the default branch (ci_plan below), whether its file says
# so (`pages`) or its latest run there failed on a Pages deploy. A check names
# its workflow only by name, so a run goes with the one workflow of that name,
# and what is known of it comes from its file on the default branch. A run that
# matches no workflow, or more than one, is held, and so is one whose file
# collect.sh did not read whole (`file` is not "ok"), since every flag is false
# then. A snapshot from before `file` records no read, and then only `pages`
# and a failed Pages deploy hold a run, as before.
def pr_failed_runs($c; $workflows):
  any($workflows[]; .file != null) as $reads
  | [$c[] | select(.result | bad_result)
      | {id: (.url // "" | capture("/actions/runs/(?<id>[0-9]+)").id | tonumber), name: .workflow}]
  | group_by(.id)
  | map(([.[].name | select(type == "string" and . != "")] | unique) as $names
      | ($names | if length == 1 then .[0] else null end) as $name
      | [$workflows[] | select($name != null and .name == $name)] as $matches
      | ($matches | if length == 1 then .[0] else null end) as $w
      | {
          run: .[0].id, workflow: $name, path: $w.path,
          held: (
            if ($w.cause.signature // "" | IN(fresh_run_only[])) then
              "its latest run on the default branch failed on a Pages deploy (\($w.cause.signature)), so a retry would run the Pages jobs again and add a second artifact of the same name"
            elif $w.pages == true then
              "it deploys to Pages, so a retry would run its Pages jobs again and add a second artifact of the same name"
            elif ($reads | not) then null
            elif $name == null then
              "kogut cannot tell which workflow ran it, so not whether a retry would deploy to Pages again"
            elif ($matches | length) > 1 then
              "\($matches | length) workflows are named \($name), so kogut cannot tell which one ran it"
            elif $w == null then
              "no workflow of the repository is named \($name), so kogut cannot tell whether a retry would deploy to Pages again"
            elif $w.file == "unread" then
              "its workflow file could not be read on the default branch, so kogut cannot tell whether it deploys to Pages"
            elif $w.file == "missing" and ($w.path // "" | startswith("dynamic/")) then
              "it is one of GitHub's own workflows, which has no file to read or to retry it by"
            elif $w.file == "missing" then
              "its workflow file is not on the default branch, so kogut cannot tell whether it deploys to Pages"
            elif $w.file != "ok" then
              "its workflow is not active, so kogut did not read its file"
            else null end)
        });

# What a red PR may retry (`retry`), and the failed runs held back from it with
# the reason for each (`retry_held`), when $may says the PR is one to retry.
# run-workflow.sh retries only a run `retry` names.
def pr_retry($c; $workflows; $may; $reason):
  pr_failed_runs($c; $workflows) as $runs
  | [$runs[] | select(.held == null) | .run] as $free
  | {
      retry: (if $may and $free != [] then {runs: $free, reason: $reason} else null end),
      retry_held: (if $may then [$runs[] | select(.held != null) | {run, workflow, path, reason: .held}] else [] end)
    };

# The Dependabot command that would get a stuck PR moving, if any. Only what
# Dependabot and the owner wrote after the head commit counts, so anyone else's
# comment, or a Dependabot message they copied, changes nothing. Commands go out
# under the owner's login, because Dependabot refuses them from the App and from
# anyone else without push access. That refusal is not an answer about the PR,
# so it is left out. Once the owner has asked, kogut waits for a new head: one
# command per head, so it never loops.
# Dependabot rebases a conflicting PR on its own, so a conflict counts only
# after a day without a rebase. A comment from Dependabot means it tried. When
# it says someone else edited the PR, recreating it is the way out; any other
# answer is for the owner to read, and a command would only repeat it.
# A red PR that no command would give a new head names the failed Actions runs
# a retry may clear (`retry`), and those it holds back (`retry_held`, see
# pr_retry above). Whether the failure comes from the update is the reader's
# call, and run-workflow.sh retries each run once.
# A PR whose head commit and comments could not be read (`timeline_unread`)
# gets neither: without its comments, a command the owner already asked on this
# head, or Dependabot's answer to it, looks like none, and the command would go
# out again under the owner's login.
def dependabot_command($owner; $base_at; $workflows):
  checks as $c
  | (.timeline_unread == true) as $unread
  | (.head_committed_at // .createdAt) as $head_at
  | ([.comments[]? | select(.createdAt > $head_at)] | sort_by(.createdAt)) as $since
  | ([$since[] | select((.author.login | is_app("dependabot"))
      and (.body // "" | contains("only users with push access") | not))] | last) as $note
  | ([$since[] | select(.author.login == $owner
      and (.body // "" | test("^@dependabot (rebase|recreate)\\s*$")))] | last) as $asked
  | ((now_ts - ($head_at | fromdateiso8601)) / 86400) as $head_age
  | ([$c[] | select(.result | bad_result) | .at // empty] | max) as $failed_at
  | (if $unread or $asked then null
     elif $note then
       (if $note.body // "" | test("edited by someone other than Dependabot") then
          {name: "recreate", reason: "someone other than Dependabot edited it, so Dependabot will not rebase it"}
        else null end)
     elif .mergeStateStatus == "BEHIND" then {name: "rebase", reason: "behind the default branch"}
     elif .mergeable == "CONFLICTING" and $head_age >= 1 then
       {name: "rebase", reason: "conflicts with the default branch, and Dependabot has not rebased it in a day"}
     elif checks_state($c) == "red" and $failed_at != null and $base_at != null and $base_at > $failed_at then
       {name: "rebase", reason: "red on an older base: the default branch has moved since the checks failed"}
     else null end) as $command
  | pr_retry($c; $workflows;
      checks_state($c) == "red" and $command == null and $asked == null and ($unread | not)
        and .mergeable == "MERGEABLE";
      "red on its current head, and no command would give it a new one") as $retry
  | {
      head_committed_at: $head_at,
      dependabot_note: ($note | if . then {at: .createdAt, text: (.body // "" | split("\n")[0] | .[0:200])} else null end),
      asked: ($asked | if . then {command: (.body | capture("^@dependabot (?<c>[a-z]+)").c), at: .createdAt} else null end),
      command: $command,
      retry: $retry.retry,
      retry_held: $retry.retry_held,
      timeline_unread: $unread
    };

# The cooldown on what a kogut PR locks. A lockfile kogut regenerated can take in
# a hostile release as easily as Dependabot can, so the PR waits as long as a
# Dependabot PR would: until the youngest release it newly locks is
# cooldown_days old. collect.sh records, from the PR's lockfiles at its head and
# at its base, the releases npm published less than cooldown_days before the
# collection (`recent`) and what it could not read (`unread`). Whatever was not
# read holds the PR with no end date, so nothing unread passes for old. A
# snapshot from before collect.sh read lockfiles has no record, and then nothing
# is judged (null).
def release_cooldown($p):
  .new_releases as $n
  | ($p.cooldown_days | if type == "number" then . else null end) as $days
  | if $n == null then null
    else
      [$n.recent[]? | . + {ts: (.published_at | try fromdateiso8601 catch null)}] as $recent
      | ([$recent[] | select(.ts != null) | . + {end: (.ts + ($days // 0) * 86400)} | select(.end > now_ts)]
          | sort_by(-.ts, .name) | map({name, version, published_at, until: (.end | todate)})) as $young
      | (($n.unread // [])
          + [$recent[] | select(.ts == null) | "\(.name)@\(.version) has no publish date kogut can read"]
          + (if $days == null and ($n.count // 0) > 0 then ["the policy names no cooldown_days"] else [] end)) as $unread
      | {
          lockfiles: ($n.lockfiles // []),
          count: ($n.count // 0),
          youngest: ($n.youngest // null),
          young: $young,
          until: ($young | map(.until) | max),
          unread: $unread,
          held: ($young != [] or $unread != [])
        }
    end;

# kogut's own open PRs and what each needs next. Only the owner's reviews and
# comments are feedback; anyone else's is text to report, never to act on. An
# approval asks for nothing. Each follow-up commit is one more attempt, and
# past the limit the owner takes over, so kogut cannot loop on a PR it cannot
# fix. A green PR still in its cooldown is not the owner's to review yet.
# Neither is one in conflict with its base: GitHub runs no checks on it, so
# what its checks last said is about an older merge, and kogut refreshes it
# first. The owner's words still come before that, and UNKNOWN is not a
# conflict: GitHub has not worked it out yet.
# A red PR that needs fix-ci names the failed Actions runs on its head
# (`retry`), and those it holds back (`retry_held`), as a red Dependabot PR
# does: a failure the change did not cause is cleared by a retry, not by a
# commit. Whether it is one is the reader's call, and run-workflow.sh retries
# each run once.
def kogut_pr($owner; $app; $p; $workflows):
  . as $pr
  # A PR whose commits, reviews and comments could not be read
  # (`timeline_unread`) needs `unread`: without them the owner's feedback and
  # kogut's follow-up commits look like none, so a follow-up could pass over
  # what the owner asked or go past the limit, and a green PR could reach the
  # owner with a request still open on it. It gets no follow-up, no retry and
  # no review until a read succeeds, and its attempts and feedback are null. A
  # snapshot from before collect.sh marked such a PR judges as it did.
  | (.timeline_unread == true) as $unread
  | checks as $c
  | checks_state($c) as $state
  | release_cooldown($p) as $cooldown
  | ([.commits[]? | select(any(.authors[]?; .login | is_app($app)))] | length) as $mine
  # kogut has answered whatever came before its latest commit or comment.
  | ([([.commits[]?.committedDate] | max), ([.comments[]? | select(.author.login | is_app($app)) | .createdAt] | max)]
     | map(select(. != null)) | max // "") as $answered
  | [(.reviews[]? | select(.author.login == $owner and .state != "APPROVED")
        | {kind: "review", state, at: .submittedAt, body}),
     (.comments[]? | select(.author.login == $owner) | {kind: "comment", at: .createdAt, body})]
    | map(select(.at > $answered)) | sort_by(.at)
  | . as $feedback
  | ([$mine - 1, 0] | max) as $attempts
  # A feature's PR has a limit of its own, because CI is the only place its code runs.
  | ($pr.body // "" | test("<!-- kogut-feature: [0-9]+ -->")) as $feature
  | (if $feature then $p.feature.followup_limit // $p.followup_limit else $p.followup_limit end) as $limit
  | ($pr.mergeable == "CONFLICTING") as $conflict
  | (if $unread then "unread"
     elif ($state == "red" or $feedback != [] or $conflict) and $attempts >= $limit then "owner"
     elif $feedback != [] then "answer"
     elif $conflict then "refresh"
     elif $state == "red" then "fix-ci"
     elif $state == "green" and $cooldown.held == true then "cooldown"
     elif $state == "green" then "review"
     else "wait" end) as $needs
  | pr_retry($c; $workflows; $needs == "fix-ci" and $pr.mergeable == "MERGEABLE" and ($unread | not);
      "red on its current head, where a retry clears a failure the change did not cause") as $retry
  | {
      number: $pr.number, title: $pr.title, url: $pr.url,
      branch: $pr.headRefName,
      head: $pr.headRefOid,
      checks: $state,
      failing: failing($c),
      mergeable: $pr.mergeable,
      attempts: (if $unread then null else $attempts end),
      feature: $feature,
      feedback: (if $unread then null else $feedback end),
      timeline_unread: $unread,
      cooldown: $cooldown,
      needs: $needs,
      retry: $retry.retry,
      retry_held: $retry.retry_held
    };

# Work for kogut. A task is either an issue the owner labelled kogut-task,
# where only the owner adding that label counts (the latest label wins), so a
# stranger cannot hand kogut work; or, with $auto, one of kogut's own issues
# that the owner agreed it may take on without a label (see tasks below). A
# kogut PR that names the issue carries the task on, and follow-ups take it
# from there. Once kogut has answered on the issue, the task waits until the
# owner speaks again.
def task($owner; $app; $kogut_prs; $auto):
  . as $t
  | ([.labeled[]?] | sort_by(.at) | last) as $label
  | [$kogut_prs[] | select((.body // "") | test("(?i)\\b(closes|fixes|resolves|refs) #\($t.number)\\b")) | .number] as $prs
  | ([.comments[]? | select(.author.login | is_app($app)) | .createdAt] | max) as $answered
  | ([$label.at, (.comments[]? | select(.author.login == $owner) | .createdAt)] | map(select(. != null)) | max) as $asked
  | {
      number, title, url,
      author: .author.login,
      labeled_by: $label.actor,
      auto: $auto,
      # A kogut issue keeps tracking its finding, so a PR refers to it rather than closing it.
      finding: ((.body // "") | contains("<!-- kogut-finding:")),
      prs: $prs,
      needs: (
        if ($auto | not) and $label.actor != $owner then "unauthorized"
        elif $prs != [] then "in-progress"
        elif $answered != null and $answered > $asked then "owner"
        else "start" end)
    };

# The tasks of one repository: the issues the owner labelled, plus kogut's own
# issues that it takes on unasked (agreed with the owner on 2026-10-30): its
# alerts issue while a critical or high alert, or a medium one Dependabot said
# it cannot update (since 2026-12-14), is in no open Dependabot PR's fixes[]
# (uncovered), and an issue it opened for a major, which means a
# migration. Only issues the App filed itself count, so a stranger cannot forge
# one by copying the marker.
# The feature requests of one repository, as feature.jq decides. Only an open
# issue with the owner's label gets this far; the label is checked again on GitHub
# before anything is posted or opened.
def features($r; $owner; $app; $p):
  ($r.name | IN($p.feature.repos[]?)) as $enabled
  | [$r.prs[] | select(.author.login == "app/\($app)")] as $kprs
  | [($r.features // [])[] | . as $t
      | [$kprs[] | select((.body // "") | test("(?i)\\b(closes|fixes|resolves|refs) #\($t.number)\\b")) | .number] as $prs
      | {number, title, url, prs: $prs, needs: feature_needs($owner; $app; $enabled; $prs)}];

def finding_key: [(.body // "") | capture("<!-- kogut-finding: (?<k>.+?) -->").k][0];

def tasks($r; $owner; $app):
  . as $d
  | [$r.prs[] | select(.author.login == "app/\($app)")] as $kprs
  | [($r.tasks // [])[] | task($owner; $app; $kprs; false)] as $labelled
  | ($d.findings | map({key, value: .}) | from_entries) as $found
  | $labelled + [($r.kogut_issues // [])[]
      | select(.author.login | is_app($app))
      | . as $i | select([$labelled[].number] | index($i.number) | not)
      | finding_key as $k
      | select($k != null and $found[$k] != null)
      | select(($k | startswith("major:")) or ($k == "alerts" and $found[$k].facts.uncovered != []))
      | task($owner; $app; $kprs; true)];

def other_pr($p):
  checks as $c
  | (.createdAt | days_since) as $age
  | {
      number, title, url,
      author: .author.login,
      draft: .isDraft,
      age_days: $age,
      checks: checks_state($c),
      failing: failing($c),
      stale: ($age >= $p.stale_pr_days)
    };

# Which branches can go. Squash merges are the norm, so git cannot tell what is
# merged: a branch is prunable only when its tip is exactly the head of a PR from
# this repository merged into the default branch, so a commit added after the
# merge keeps it, and so does a merge into another branch that may never land.
# It must not be the default branch or protected, and no open PR may use it as
# head or base. gh pr list reads 100 open PRs; past that one could go unseen, so nothing
# is prunable. Everything else is kept with its reason: a branch with no PR, an
# unmerged one or one with later commits is the owner's work.
def branch_report($r):
  ($r.branches // {status: "unavailable", items: []}) as $b
  | (($r.prs | length) < 100) as $all_open
  | [$b.items[] | . as $x
      | [$r.prs[] | select(.headRefName == $x.name) | .number] as $open_prs
      | ($open_prs + [$x.prs[] | select(.state == "OPEN") | .number] | unique) as $open_head
      | [$r.prs[] | select(.baseRefName == $x.name) | .number] as $open_base
      | [$x.prs[] | select(.state == "MERGED" and (.cross | not))] as $merged
      | ([$merged[] | select($x.tip != null and .head == $x.tip)] | first) as $match
      | ($match != null and $match.base == $r.repo.default_branch) as $landed
      | if $x.name == $r.repo.default_branch then {name, kind: "default", reason: "the default branch"}
        elif $x.protected then {name, kind: "protected", reason: "protected by a rule"}
        elif $open_head != [] then {name, kind: "open-pr", reason: "head of open PR #\($open_head[0])"}
        elif $open_base != [] then {name, kind: "open-pr", reason: "base of open PR #\($open_base[0])"}
        elif ($all_open | not) then {name, kind: "unread", reason: "over 100 open PRs, so one could use it unseen"}
        elif $landed then {name, tip, pr: $match.number, merged_into: $match.base}
        elif $match then {name, kind: "merged-elsewhere", reason: "PR #\($match.number) merged it into \($match.base), not the default branch"}
        elif $merged != [] then {name, kind: "later-commits", reason: "its tip is not the head of merged PR #\($merged[0].number)"}
        elif $x.prs != [] then {name, kind: "not-merged", reason: "no merged PR from this repository (see PR #\($x.prs[0].number))"}
        else {name, kind: "no-pr", reason: "no PR"} end]
  | {
      status: $b.status,
      prunable: map(select(.kind == null)),
      kept: map(select(.kind != null))
    };

# Open Dependabot alerts, summed by severity and grouped per package, worst
# first: one repository can carry a hundred alerts for a dozen packages. The
# individual alerts stay in the snapshot.
def alert_summary:
  {
    total: length,
    by_severity: (reduce .[] as $a ({}; .[$a.severity] += 1)),
    packages: (group_by(.package) | map(
      max_by(.severity | severity_rank) as $worst
      | {
          package: $worst.package,
          severity: $worst.severity,
          count: length,
          patched: ([.[].patched | select(. != null)] | unique),
          url: $worst.url
        })
      | sort_by(-(.severity | severity_rank), -.count, .package))
  };

# The Node line a pin names: "20", "v20", "20.11.1", or an LTS codename such as
# "lts/iron". Anything else (lts/*, node, stable) names no fixed line.
def pin_line($schedule):
  (. // "" | gsub("^\\s+|\\s+$"; "")) as $p
  | if $p | test("^v?[0-9]+(\\.[0-9]+){0,2}$") then $p | ltrimstr("v") | split(".")[0] | tonumber
    elif ($p | test("^lts/[a-zA-Z]+$")) and $schedule != null then
      ($p[4:] | ascii_downcase) as $name
      | [$schedule | to_entries[] | select((.value.codename // "" | ascii_downcase) == $name)
          | .key | ltrimstr("v") | tonumber?] | first
    else null end;

# The versions a pin can resolve to, as [lowest, highest]: a pin that leaves out
# a part stands for everything under it, so a bare "22" is the whole line.
def pin_span($line):
  999999 as $big
  | (. // "" | gsub("^\\s+|\\s+$"; "") | ltrimstr("v")) as $p
  | if $p | test("^[0-9]+(\\.[0-9]+){0,2}$") then
      ($p | split(".") | map(tonumber)) as $n
      | [($n + [0, 0])[:3], ($n + [$big, $big])[:3]]
    else [[$line, 0, 0], [$line, $big, $big]] end;

# One comparator of an engines range as bounds, or null when it cannot be read.
# Each bound has a side, the version it is at, and whether that version is out.
def comparator_bounds:
  sub("(\\.[xX*])+$"; "") as $t
  | if $t | IN("*", "x", "X") then []
    else ([$t | capture("^(?<op>>=|<=|>|<|=|\\^|~)?v?(?<v>[0-9]+(\\.[0-9]+){0,2})$")] | first) as $c
    | if $c == null then null else
        ($c.v | split(".") | map(tonumber)) as $n
        | ($n | length) as $parts
        | (($n + [0, 0])[:3]) as $at
        # The first version past a partial one: 22 → 23.0.0, 22.1 → 22.2.0.
        | (if $parts == 1 then [$n[0] + 1, 0, 0] elif $parts == 2 then [$n[0], $n[1] + 1, 0] else $at end) as $past
        | ($c.op // "=") as $op
        | if $op == ">=" then [{side: "lo", at: $at, out: false}]
          elif $op == ">" then
            (if $parts == 3 then [{side: "lo", at: $at, out: true}] else [{side: "lo", at: $past, out: false}] end)
          elif $op == "<" then [{side: "hi", at: $at, out: true}]
          elif $op == "<=" then
            (if $parts == 3 then [{side: "hi", at: $at, out: false}] else [{side: "hi", at: $past, out: true}] end)
          elif $op == "=" then
            (if $parts == 3 then [{side: "lo", at: $at, out: false}, {side: "hi", at: $at, out: false}]
             else [{side: "lo", at: $at, out: false}, {side: "hi", at: $past, out: true}] end)
          elif $op == "^" then
            (if $n[0] == 0 then null
             else [{side: "lo", at: $at, out: false}, {side: "hi", at: [$n[0] + 1, 0, 0], out: true}] end)
          else
            [{side: "lo", at: $at, out: false},
             {side: "hi", at: (if $parts == 1 then [$n[0] + 1, 0, 0] else [$n[0], $n[1] + 1, 0] end), out: true}]
          end
      end
    end;

# An engines range as a list of comparator sets joined by ||, or null when any
# part of it cannot be read. A range kogut cannot read is never a conflict.
def engine_sets:
  gsub("(?<op>>=|<=|>|<|=|\\^|~)\\s+"; "\(.op)")
  | split("||") | map(gsub("^\\s+|\\s+$"; ""))
  | map(if . == "" then null
        else [splits("\\s+") | comparator_bounds] | if any(.[]; . == null) then null else add // [] end end)
  | if . == [] or any(.[]; . == null) then null else . end;

# Whether a comparator set leaves any version between $lo and $hi.
def set_allows($lo; $hi):
  ([{at: $lo, out: false}] + map(select(.side == "lo")) | max_by([.at, .out])) as $l
  | ([{at: $hi, out: false}] + map(select(.side == "hi")) | min_by([.at, (.out | not)])) as $h
  | $l.at < $h.at or ($l.at == $h.at and ($l.out | not) and ($h.out | not));

# A line's place in Node's release schedule on the given day.
def node_phase($today):
  if . == null then "unknown"
  elif .end != null and $today >= .end then "eol"
  elif .maintenance != null and $today >= .maintenance then "maintenance"
  elif .lts != null and $today >= .lts then "active"
  elif .start != null and $today >= .start then "current"
  else "unknown" end;

# The Node pin of one repository against the release schedule and its own
# engines. Without the schedule, or when a file could not be read, kogut judges
# nothing (`judged` is false), and an open issue stays open: it does not know
# that the finding is gone. A line on maintenance is worth saying, but only a
# line past its end of life or a pin outside engines is `flagged`. A repository
# without a pin has nothing to judge.
def runtime_signal($schedule):
  (.runtime // {}) as $raw
  | (now_ts | floor | todate | .[0:10]) as $today
  | ($raw.pin | pin_line($schedule)) as $line
  | (if $line == null or $schedule == null then null else $schedule["v\($line)"] end) as $entry
  | ($entry | node_phase($today)) as $phase
  | ($raw.engines // null) as $engines
  | (if $engines == null then null else $engines | engine_sets end) as $sets
  | ($schedule != null and $raw.read_error == false) as $judged
  | (if $line == null or $sets == null then false
     else ($raw.pin | pin_span($line)) as [$lo, $hi] | any($sets[]; set_allows($lo; $hi)) | not end) as $conflict
  | {
      file: ($raw.file // null),
      pin: ($raw.pin // null),
      line: $line,
      phase: $phase,
      since: (if $phase == "eol" then $entry.end elif $phase == "maintenance" then $entry.maintenance else null end),
      active_lts: (if $schedule == null then null
        else [$schedule | to_entries[] | select((.value | node_phase($today)) == "active")
                | .key | ltrimstr("v") | tonumber?] | max end),
      engines: $engines,
      engines_readable: ($engines == null or $sets != null),
      conflict: $conflict,
      judged: $judged,
      flagged: ($judged and ($phase == "eol" or $conflict))
    };

# The repository's Actions secrets by age, oldest first. GitHub gives names and
# dates, never a value or an expiry, so age is all kogut can go by: at
# policy.secret_warn_days a token is old enough that it may have expired, early
# enough to warn before a 90-day one runs out. policy.secret_ignore names the
# ones that do not expire. Without a list (`status` is not "ok") kogut knows
# nothing about them, which says neither that they are fine nor that they are not.
def secrets_signal($p):
  (.secrets // {status: "unavailable", items: []}) as $s
  # A snapshot from before the setting existed still gets the default.
  | ($p.secret_warn_days // 80) as $warn
  | ($p.secret_ignore // []) as $ignore
  | {
      status: $s.status,
      warn_days: $warn,
      items: ([$s.items[]
        | (.updated_at | if . then days_since else null end) as $age
        | {name, updated_at, age_days: $age,
           stale: ($age >= $warn and (.name | IN($ignore[]) | not))}]
        | sort_by(-(.age_days // 0), .name))
    };

# What holds back a workflow whose latest run GitHub refused to start.
def cannot_start:
  "GitHub refused to start its latest run (startup_failure), and a retry or a run started by hand is refused the same way: the workflow file or the repository's Actions settings has to change";

# Workflows GitHub refuses to start (startup_failure), read from each one's runs
# on every branch and from every event, newest first. ci_failing reads only the
# default branch, where a refused pull_request_target run on a PR's branch never
# shows: Dependabot auto-merge in ephemeral-k8s-test-envs was refused on every
# PR from 5 Dec 2026, unseen for three days.
# The streak is the refusals since the last run that started (passed, failed or
# timed out). A skipped or cancelled run says nothing, as in health: a job
# skipped by its `if` may come from a PR's own version of the file. The runs of
# a PR's branch read that branch's file, so refusals there alone are that PR's
# business, as a red PR is; a streak is the repository's (`scope`) when one of
# its runs read the default branch's file, on that branch or from
# pull_request_target, or when it reaches two branches, which one PR's file
# cannot explain. Like a red workflow, it becomes a finding (`flagged`) at two
# in a row, or at one left for a day, which a workflow that runs weekly needs.
# A refusal is not retried: a retry, or a run started by hand, is refused the
# same way. Branch names are not kept, since a fork names its own.
def startup_signal($r):
  ($r.startup // {status: "unavailable", runs: {}}) as $s
  | {
      status: $s.status,
      workflows: [$r.workflows[] | select(.state == "active" and (.path | startswith(".github/workflows/"))) | . as $w
        | ($s.runs[$w.id | tostring] // [])
        | map(select(.status == "completed" and (.conclusion | IN("success", "failure", "timed_out", "startup_failure"))))
        | sort_by(.created_at, .id) | reverse
        | . as $said
        | ((map(.conclusion == "startup_failure") | index(false)) // ($said | length)) as $n
        | select($n > 0)
        | $said[:$n] as $streak
        | ([$streak[].head_branch] | unique | length) as $branches
        # A fork's own main is no more the default branch than any other branch.
        | (any($streak[]; (.head_branch == $r.repo.default_branch and .fork != true) or .event == "pull_request_target")
            or $branches >= 2) as $wide
        | ($streak[-1].created_at) as $since
        | {
            id: $w.id, name: $w.name, path: $w.path,
            action: null,
            held: cannot_start,
            streak: $n,
            of_runs: ($said | length),
            since: $since,
            last_started_at: ($said[$n].created_at // null),
            branches: $branches,
            events: ([$streak[].event | select(type == "string" and test("^[a-z_]+$"))] | unique),
            latest_run: ($streak[0] | {id, event, created_at, url}),
            scope: (if $wide then "repository" else "branch" end),
            flagged: ($wide and ($n >= 2 or ($since | days_since) >= 1))
          }]
    };

# The Node majors the default branch's docs state as requirements, against the
# pin. collect.sh keeps only numbers of the text (doc-node.jq): per file, each
# major and whether its line names the pin file (`pin`). A major is stale
# (`stale[]`) when it is not the pin's line and the line names the pin file,
# or it is above the pin, which the pin does not meet, or no `engines.node`
# allows it. So "Node.js 22.12+ (pinned in .nvmrc)" next to a pin of 26 is
# stale whatever engines says, while flakemetry's "Node 22.18 or later" next to
# engines >=22.18 is the floor the project supports, as an engines kogut
# cannot read is never a conflict. Nothing is judged (`judged`) when the docs
# or the pin could not be read, and then an open issue stays open. A repository
# without a pin, or whose pin names no fixed line, has nothing to judge.
def docs_signal($rt):
  (.docs // {status: "unavailable", files: [], read: 0, skipped: 0}) as $d
  | ($rt.line) as $line
  | ($rt.engines) as $engines
  | (if $engines == null then null else $engines | engine_sets end) as $sets
  | ($d.status == "ok" and .runtime.read_error == false) as $judged
  | {
      status: $d.status,
      read: ($d.read // 0),
      skipped: ($d.skipped // 0),
      judged: $judged,
      pin_file: $rt.file,
      line: $line,
      stale: (if $judged and $line != null then
          [$d.files[]? | {path, majors: ([.node[]? | select(.major != $line and (.pin or .major > $line
              or $engines == null
              or ($sets != null and (. as $s | any($sets[]; set_allows([$s.major, 0, 0]; [$s.major, 999999, 999999])) | not))))
            | .major] | unique)}
            | select(.majors != [])]
        else [] end)
    };

# The social preview, rendered from .github/assets/social-preview.html into
# social-preview.png: when the page's last commit is newer than the image's,
# the image may show what the page no longer says. Without both files there is
# nothing to judge, and a failed read (`status`) keeps an open issue open.
def social_preview_signal:
  (.social_preview // {status: "unavailable"}) as $s
  | {
      status: $s.status,
      html_at: ($s.html_at // null),
      png_at: ($s.png_at // null),
      stale: ($s.status == "ok" and $s.html == true and $s.png == true
        and ($s.html_at | type) == "string" and ($s.png_at | type) == "string" and $s.html_at > $s.png_at)
    };

# A PR that cuts a release: a changesets version PR, by the title changesets
# gives it ("Version Packages") or the owner gives it ("chore: version
# packages"), or by the branch changesets/action pushes, and a release PR in the
# owner's own convention, "chore(release): the changelog for v0.5.0".
def version_pr:
  (.title // "" | ascii_downcase | sub("^\\s+"; "") | sub("\\s+$"; "")) as $t
  | $t == "chore: version packages" or $t == "version packages"
    or ($t | test("^chore\\(release\\)!?:"))
    or ((.headRefName // "") | startswith("changeset-release/"));

# A commit a release would bring its users: a feature, a fix or a performance
# change, or anything marked breaking with "!". Docs, tests, CI, builds and
# chores, Dependabot's updates among them, ride along with the next release
# and never ask for one.
def releasable: (.type | IN("feat", "fix", "perf")) or .breaking == true;

# Merged work that waits for a release. flakemetry merged a reporter fix (#599)
# and READMEs for two packages (#600) on 8 Dec 2026, each with a changeset, and
# nothing reaches npm until someone cuts a version PR by hand: a consumer kept
# @flakemetry/playwright-reporter 0.3.0 while the fix it needed sat unreleased.
# A repository with .changeset/config.json versions with changesets: its
# pending changesets (`count`, the ones kogut could not read included) wait,
# and the finding is the oldest left `warn_days` (policy.release_warn_days)
# with no version PR open. An empty changeset releases nothing and does not
# count. Any other repository that publishes GitHub releases waits on what
# merged since the latest one's tag, counting only `releasable` commits, since
# a stretch of docs, CI and dependency chores does not warrant a release; the
# same age and an open release PR decide. A repository that never released has
# nothing to judge, and neither has a tag the default branch has moved away
# from (`diverged`), whose commits since are not the ones a release would add.
# `judged` is false when the read failed or did not reach every changeset or
# commit, and then an open issue stays open; so does one whose work still
# waits while a version PR is open, since the PR can still be closed unmerged.
# policy.release_ignore names the repositories whose releases are milestones
# rather than something anyone waits for, such as one in maintenance mode or a
# test suite nobody installs: kogut judges nothing there and says nothing, and
# an issue it opened before is closed. A release PR the owner opens there is
# still the owner's to merge, so it is still listed.
def release_signal($r; $p; $app):
  ($r.release // {status: "unavailable", changesets: null, latest: null}) as $s
  # A snapshot from before the setting existed still gets the default.
  | ($p.release_warn_days // 7) as $warn
  | [$r.prs[] | select(version_pr)
      | {number, url, draft: (.isDraft == true), kogut: (.author.login == "app/\($app)"), created_at: .createdAt}] as $prs
  | ($r.name | IN(($p.release_ignore // [])[])) as $ignored
  | (if $ignored or $s.status != "ok" then null
     elif $s.changesets != null then "changesets"
     elif $s.latest != null then "release"
     else null end) as $mechanism
  | {status: (if $ignored then "ignored" elif $mechanism == "changesets" and $s.changesets.status != "ok" then "unavailable" else $s.status end),
     mechanism: $mechanism, warn_days: $warn, version_prs: $prs}
  + if $mechanism == "changesets" then
      $s.changesets as $c
      | [$c.files[]? | select(.releases != [])] as $pending
      | ($c.skipped // 0) as $skipped
      | (if $c.status == "ok" then ($pending | length) + $skipped else 0 end) as $count
      | ([$pending[].added_at | select(type == "string")] | min) as $oldest
      | {
          judged: ($c.status == "ok" and $skipped == 0),
          count: $count,
          unread: ([$pending[] | select(.releases == null)] | length),
          skipped: $skipped,
          oldest_at: $oldest,
          packages: ([$pending[] | .releases // [] | .[]] | group_by(.package) | map(max_by(.bump | semver_rank))),
          waiting: ($count > 0),
          flagged: ($c.status == "ok" and $oldest != null and ($oldest | days_since) >= $warn and $prs == [])
        }
    elif $mechanism == "release" then
      $s.latest as $l
      | ($l.commits // []) as $read
      | [$read[] | select(releasable)] as $changes
      | (($l.ahead // 0) > ($read | length)) as $partial
      | ([$changes[].at | select(type == "string")] | min) as $oldest
      | {
          judged: (($l.compare | IN("ahead", "identical", "behind")) and (($partial | not) or $changes != [])),
          tag: $l.tag,
          published_at: $l.published_at,
          url: $l.url,
          compare: $l.compare,
          commits_since: ($l.ahead // 0),
          partial: $partial,
          count: ($changes | length),
          by_type: ($changes | group_by(.type) | map({key: .[0].type, value: length}) | from_entries),
          breaking: ([$changes[] | select(.breaking)] | length),
          oldest_at: $oldest,
          waiting: ($l.compare == "ahead" and $changes != []),
          flagged: ($l.compare == "ahead" and $oldest != null and ($oldest | days_since) >= $warn and $prs == [])
        }
    else {judged: ($ignored or $s.status == "ok"), waiting: false, flagged: false} end;

# What kogut tracks as issues, one per finding. The key stays the same from one
# run to the next, so a finding's issue is updated instead of opened again, and
# closed once the finding is gone. An `auto` finding gets its issue without the
# model; a major gets one only when the model's review says the owner must act.
def major_name: if startswith("@") then split("/")[0] + "/*" else . end;

def findings:
  . as $r
  | [
      ($r.ci_failing[]
        # Dependabot's own runs are not the repository's CI: a red one usually
        # means it cannot lift a transitive package. The report still lists them.
        | select(.path | startswith("dynamic/dependabot/") | not)
        # One red run can be a blip; two in a row, or one left red for a day, is not.
        | select(.failing_streak >= 2
            or (.latest_run.created_at | if . then days_since >= 1 else false end))
        | {key: "ci:\(.path)", kind: "ci", auto: true,
           title: "CI: \(.name) is failing on \($r.default_branch)",
           facts: {workflow: .name, path, failing_streak, of_runs, last_success_at, latest_run}}),
      ($r.ci_startup.workflows[] | select(.flagged)
        | {key: "ci:startup:\(.path)", kind: "ci-startup", auto: true,
           title: "CI: \(.name) cannot start",
           facts: {workflow: .name, path, streak, of_runs, since, last_started_at, branches, events, latest_run}}),
      ($r.workflows_disabled[]
        | {key: "workflow-disabled:\(.path)", kind: "workflow-disabled", auto: true,
           title: "CI: \(.name) is disabled",
           facts: {workflow: .name, path, state}}),
      # A package whose worst alert is medium joins only while kogut takes it on:
      # Dependabot said it cannot update it, and no open PR fixes it.
      ([$r.alerts.packages[] | select(.severity | IN("critical", "high"))] as $serious
        | [$r.alerts.packages[] | select(.severity == "medium" and (.package | IN($r.alerts.uncovered[])))] as $stuck
        | if $serious == [] and $stuck == [] then empty else
            {key: "alerts", kind: "alerts", auto: true,
             title: (if $serious != [] then "Security: critical and high Dependabot alerts"
                     else "Security: medium Dependabot alerts Dependabot cannot update" end),
             facts: {by_severity: $r.alerts.by_severity, packages: ($serious + $stuck),
               uncovered: [($serious + $stuck)[] | select(.package | IN($r.alerts.uncovered[])) | .package],
               not_possible: [$r.alerts.not_possible[] | select(.package | IN([($serious + $stuck)[].package][]))]}}
          end),
      # What only this machine or this reading knows is in the report and in no
      # issue: an issue is public, and nobody can fix it in the repository.
      (($r.hygiene_issues - $r.hygiene_notes) as $gaps
        | if $gaps == [] then empty else
            {key: "hygiene", kind: "hygiene", auto: true,
             title: "Repository hygiene gaps",
             facts: {issues: $gaps}}
          end),
      ($r.runtime | select(.flagged)
        | {key: "runtime:node", kind: "runtime", auto: true,
           title: (if .phase == "eol" then "Runtime: Node \(.line) is past its end of life"
                   else "Runtime: Node \(.line) in \(.file) is outside engines" end),
           facts: {file, pin, line, phase, since, active_lts, engines, conflict}}),
      ($r.docs | select(.stale != [])
        | ([.stale[].majors[]] | unique | map("\(.)") | and_list) as $majors
        | {key: "docs:node", kind: "docs-node", auto: true,
           title: (if (.stale | length) == 1 then "Docs: \(.stale[0].path) names Node \($majors), but \(.pin_file) pins \(.line)"
                   else "Docs: \(.stale | length) files name Node \($majors), but \(.pin_file) pins \(.line)" end),
           facts: {pin_file, line, engines: $r.runtime.engines, files: .stale}}),
      ($r.social_preview | select(.stale)
        | {key: "docs:social-preview", kind: "docs-social-preview", auto: true,
           title: "Docs: the social preview is older than the page it is rendered from",
           facts: {html_at, png_at}}),
      ($r.release | select(.flagged and .mechanism == "changesets")
        | {key: "release:pending", kind: "release-pending", auto: true,
           title: "Release: \(.count) changeset\(if .count == 1 then " waits" else "s wait" end) for a version PR",
           facts: {count, oldest_at, packages, unread, warn_days}}),
      ($r.release | select(.flagged and .mechanism == "release")
        | {key: "release:unreleased", kind: "release-unreleased", auto: true,
           title: "Release: \(.count) change\(if .count == 1 then "" else "s" end) merged since \(.tag // "the latest release") \(if .count == 1 then "is" else "are" end) not released",
           facts: {tag, published_at, url, commits_since, partial, count, by_type, breaking, oldest_at, warn_days}}),
      ([$r.secrets.items[] | select(.stale)] as $stale
        | if $stale == [] then empty else
            {key: "secrets:age", kind: "secrets", auto: true,
             title: (if ($stale | length) == 1
                     then "Secrets: \($stale[0].name) is old enough that it may have expired"
                     else "Secrets: \($stale | length) secrets are old enough that they may have expired" end),
             facts: {warn_days: $r.secrets.warn_days, secrets: ($stale | map({name, updated_at, age_days}))}}
          end),
      ([$r.dependabot_prs[] | select(.semver == "major") as $pr
          | [($pr.bump // empty), $pr.updates[]] | map(select(.semver == "major")) | unique_by(.package)[]
          | {name: (.package | major_name), version: "\(.package) \(.from) → \(.to)", pr: ($pr | {number, title, url})}]
        | group_by(.name)[]
        | {key: "major:\(.[0].name)", kind: "major", auto: false,
           title: "Major upgrade: \(.[0].name)",
           facts: {prs: (group_by(.pr.number) | map(.[0].pr + {versions: (map(.version) | unique)}))}})
    ]
  # The slug names the file the model writes the diagnosis to.
  | map(. + {slug: (.key | ascii_downcase | gsub("@"; "at-") | gsub("[^a-z0-9]+"; "-") | ltrimstr("-") | rtrimstr("-"))});

# Health of one workflow on the default branch, newest run first. Cancelled
# and skipped runs say nothing about health and are left out.
def health($runs):
  ($runs | map(select(.status == "completed"
    and (.conclusion | IN("success", "failure", "timed_out", "startup_failure"))))) as $done
  | {
      total: ($done | length),
      failures: ($done | map(select(.conclusion != "success")) | length),
      streak: (($done | map(.conclusion == "success") | index(true)) // ($done | length)),
      latest: ($done[0] // null),
      last_success_at: ($done | map(select(.conclusion == "success")) | first | .created_at?)
    };

# Which workflows have given their verdict on the head of the default branch.
# ci_failing goes by each workflow's newest verdict, whatever commit it was on:
# on 16 Dec 2026 flakemetry's head was a merge its own workflow had made, CI was
# still running there, and main read as green from the commit before, so the
# next unattended merge could have landed on code nobody had tested.
# A workflow is asked when every push starts it (`push` is "every" in its file,
# or the file is unread) and it has run on a push to this branch, or when it was
# started on the head itself, by a push that matched its paths, by hand or by
# another workflow. One that only a schedule starts there is not asked, so a
# nightly run holds nothing back, and neither is one whose run its `if` skipped.
# Cancelled is no verdict, as in health. GitHub starts nothing on a push made
# with a workflow's own token, so such a head waits until somebody starts CI
# there or the next push does. `overdue` is a head six hours old, longer than
# any workflow here runs. A snapshot from before `push` was read from the files
# judges nothing (null), and one whose head could not be read says so with `sha`.
def head_verdicts($active; $runs; $sha; $at):
  if any($active[]; has("push")) | not then null
  elif $sha == null then {sha: null, committed_at: null, judged: [], unjudged: [], overdue: false}
  else
    [$active[] | select(.path | startswith("dynamic/dependabot/") | not) | . as $w
      | ($runs[.id | tostring] // []) as $all
      | [$all[] | select(.head_sha == $sha and .conclusion != "skipped")] as $here
      | select((any($all[]; .event == "push") and ($w.push == "every" or $w.file == "unread"))
          or any($here[]; .event != "schedule"))
      | {name, path, judged: ($w.health.latest != null and $w.health.latest.head_sha == $sha),
         state: (if any($here[]; .status != "completed") then "running"
           elif $here == [] then "not started"
           elif any($here[]; .conclusion == "cancelled") then "cancelled" else "no result" end)}] as $asked
    | [$asked[] | select(.judged | not) | {name, path, state}] as $unjudged
    | {
        sha: $sha,
        committed_at: $at,
        judged: [$asked[] | select(.judged) | .name],
        unjudged: $unjudged,
        overdue: ($unjudged != [] and $at != null and now_ts - ($at | fromdateiso8601) >= 6 * 3600)
      }
  end;

# What kogut may run on GitHub to settle a red workflow on the default branch.
# Nothing while a run is going. A failed run on the current head may have its
# failed jobs retried once, while the failures are few: one that keeps coming
# back is not a flake, unless causes.jq reads it as infrastructure, which goes
# on being retried once per run up to policy.infra_retry_limit failures in a row.
# A run on an older commit says nothing about the current one, and GitHub retries
# nothing older than 30 days, so then a workflow that can be started by hand runs
# again at the head, once per head.
# A workflow that deploys to Pages is never retried, and neither is a failed Pages
# deploy: a retry of the failed jobs runs the jobs that depend on them as well, so
# it uploads a second artifact of the same name, which actions/deploy-pages
# refuses, and only a fresh run can deploy.
# It is started by hand at the head, once per head, even after a retry someone
# made already, and a workflow that cannot be started waits for its next run.
# A failed run on a PR's head is held back from a retry for the same reason
# (pr_failed_runs above).
def fresh_run_reason($w):
  if ($w.cause.signature // "" | IN(fresh_run_only[])) then
    "a Pages deploy failed (\($w.cause.signature)), and only a fresh run can deploy: a retry adds a second artifact of the same name"
  elif $w.pages == true then
    "it deploys to Pages, so only a fresh run can deploy: a retry runs its Pages jobs again, which adds a second artifact of the same name"
  else null end;

def ci_action($w; $runs; $head_sha; $app; $p):
  $w.health as $h | $h.latest as $run
  | [$runs[] | select(.head_sha == $head_sha and (.triggered_by // "" | is_app($app)))] as $mine
  | fresh_run_reason($w) as $fresh
  | if $head_sha == null or $run == null or any($runs[]; .status != "completed") then null
    elif $fresh != null then
      (if $w.dispatchable and ([$mine[] | select(.event == "workflow_dispatch")] == []) then
         {name: "dispatch", reason: $fresh}
       else null end)
    elif $run.head_sha == $head_sha and ($run.created_at | days_since) < 30 then
      (if ($run.run_attempt // 1) >= 2 then null
       elif $h.streak < 3 then {name: "rerun", reason: "failed on the current head and not retried yet"}
       elif $w.cause.kind == "infra" and $h.streak < ($p.infra_retry_limit // 0) then
         {name: "rerun", reason: "failed on infrastructure (\($w.cause.signature)), which a retry can clear"}
       else null end)
    elif $w.dispatchable and $mine == [] then
      {name: "dispatch", reason: (if $run.head_sha == $head_sha then "the last run is too old for GitHub to retry"
        else "the last run was on an older commit, so it says nothing about the current head" end)}
    else null end;

# The rules above, and what holds them back. A run GitHub refused to start has
# no jobs to retry, and a run started by hand is refused like it. A refused
# token fails the same way however often it runs, and so does an update
# Dependabot cannot make. A workflow with a cron and cancel-in-progress kills a
# run started by hand when its schedule fires on the same ref, and GitHub delays
# crons by hours, so no clock says when that is. A day on the default branch does
# not depend on the delay: a daily schedule has covered the head by then, and then
# the run on the head decides. It goes by the head's date, so without one it waits.
# Whether a workflow deploys to Pages, can be started by hand or has a schedule
# that cancels comes from its file, and a file collect.sh could not read
# (`file` is "unread") says none of it: each of those is false then, the side
# that retries a Pages deploy or starts a run its schedule cancels. So nothing
# runs until a read succeeds. A snapshot from before `file` judges as it did.
# A workflow whose workflow_dispatch declares inputs (`inputs`) is not started
# with their defaults: a release workflow can default to a dry run or to a test
# registry, so the run would pass without the work that failed, and its success
# on the head would close the finding. `dispatch_with_inputs` then keeps the
# reason a run is called for, for a run whose input someone names. A snapshot
# from before `inputs` judges as it did.
def ci_plan($w; $runs; $head_sha; $head_at; $app; $p):
  ci_action($w; $runs; $head_sha; $app; $p) as $action
  | if $w.health.latest.conclusion == "startup_failure" then
      {action: null, held: cannot_start}
    elif $w.cause.kind == "credentials" then
      {action: null, held: "the run failed on a refused token (\($w.cause.signature)), and a retry cannot fix that: the owner has to replace it"}
    elif $w.cause.kind == "dependabot" then
      {action: null, held: "Dependabot could not make the update (\($w.cause.signature)), and a retry gives the same answer: a fix that lifts the package clears it"}
    elif $w.file == "unread" then
      {action: null, held: "its workflow file could not be read on the default branch, so kogut cannot tell whether it deploys to Pages, can be started by hand or has a schedule that would cancel the run: nothing runs until the next collection reads it"}
    elif $action.name == "dispatch" and $w.scheduled == true and $w.cancels == true
      and ($head_at == null or ($head_at | days_since) < 1) then
      {action: null, held: "its schedule can still cover this head and would cancel a run started by hand (cancel-in-progress)"}
    elif $action.name == "dispatch" and $w.inputs == true then
      {action: null, held: "its workflow_dispatch takes inputs, and a run with their defaults may not do the same work: it runs again only with an input named",
       dispatch_with_inputs: {reason: $action.reason}}
    elif $action == null and ($w.dispatchable | not) and fresh_run_reason($w) != null then
      {action: null, held: "\(fresh_run_reason($w)); it has no workflow_dispatch, so it waits for its next run"}
    else {action: $action, held: null} end;

.policy as $p
| .node_schedule as $node_schedule
# kogut's GitHub App: its PRs are "app/<slug>", its commits "<slug>[bot]".
| .owner as $owner
| (.app // "kogut-agent") as $app
| {
  generated_at,
  policy: $p,
  repos: [.repos[] | if .error then {name, error} else
    . as $r
    | .required_checks as $required
    | [.workflows[] | select(.state == "active") | . + {health: health($r.runs[.id | tostring] // [])}] as $active
    # Snapshots taken before last_commit_at was collected fall back to pushed_at.
    | (.repo.last_commit_at // .repo.pushed_at | days_since) as $idle
    | ([.prs[] | select(.author.login == "app/dependabot")
        | dependabot_pr($required; $r.alerts.items // []; $p)
          + dependabot_command($owner; $r.repo.last_commit_at; $r.workflows // [])]
        | split_majors | split_lockstep | map(.ready_to_merge = (.blockers == []))) as $dependabot
    | runtime_signal($node_schedule) as $runtime
    # The entries of hygiene_issues that are no gap in the repository: alerts
    # this run could not read, and a clone missing on this machine, named
    # without the path to it, since a report goes to a channel.
    | [
        (if .alerts.status == "unavailable" then "Dependabot alerts could not be read" else empty end),
        (if .local_clone.present | not then "no local clone of it (\(.local_clone.path // "" | split("/") | last // "no path set"))" else empty end)
      ] as $notes
    | {
        name,
        url: .repo.html_url,
        default_branch: .repo.default_branch,
        dependabot_prs: $dependabot,
        other_prs: [.prs[] | select(.author.login | IN("app/dependabot", "app/\($app)") | not) | other_pr($p)],
        kogut_prs: [.prs[] | select(.author.login == "app/\($app)") | kogut_pr($owner; $app; $p; $r.workflows // [])],
        branches: branch_report($r),
        ci_failing: [$active[] | select(.health.streak > 0)
          | ci_plan(.; $r.runs[.id | tostring] // []; $r.repo.head_sha; $r.repo.last_commit_at; $app; $p) as $plan | {
          id, name, path,
          action: $plan.action,
          held: $plan.held,
          cause: (.cause // {kind: "unknown", signature: null}),
          failing_streak: .health.streak,
          of_runs: .health.total,
          last_success_at: .health.last_success_at,
          latest_run: (.health.latest | {id, event, conclusion, created_at, url})
        } + ($plan | if .dispatch_with_inputs then {dispatch_with_inputs} else {} end)],
        ci_flaky: [$active[] | select(.health.streak == 0 and .health.failures > 0) | {
          name, path, failures: .health.failures, of_runs: .health.total
        }],
        ci_head: head_verdicts($active; $r.runs // {}; $r.repo.head_sha; $r.repo.last_commit_at),
        ci_startup: startup_signal($r),
        # GitHub disables a scheduled workflow after 60 days without activity;
        # one the owner disabled stays as it is.
        workflows_disabled: [.workflows[] | select(.state != "active") | {id, name, path, state,
          action: (if .state == "disabled_inactivity" then
            {name: "enable", reason: "GitHub disabled it after 60 days without activity"} else null end)}],
        alerts: (($r.dependabot_updates.not_possible // []) as $not_possible
          | (.alerts.items | alert_summary)
          + {uncovered: ($dependabot | uncovered_packages($r.alerts.items // []; $not_possible)),
             dismissable: ($dependabot | dismissable_alerts($r.alerts.items // []; $not_possible)),
             # Only Dependabot's word on an open alert, raised before that word.
             not_possible: ([($r.alerts.items // [])[] as $a | not_possible_word($a; $not_possible)[]
               | {package, directory}] | unique),
             not_possible_status: ($r.dependabot_updates | not_possible_status($r.alerts.items // []))}),
        runtime: $runtime,
        docs: docs_signal($runtime),
        social_preview: social_preview_signal,
        release: release_signal($r; $p; $app),
        secrets: secrets_signal($p),
        hygiene: {
          required_checks: $required,
          required_checks_unread: (.required_checks_unread == true),
          auto_merge: .repo.allow_auto_merge,
          delete_branch_on_merge: .repo.delete_branch_on_merge,
          dependabot_config: .dependabot_config,
          dependabot_alerts: .alerts.status,
          days_since_commit: $idle,
          local_clone: .local_clone
        },
        hygiene_issues: [
          (if ($required | length) == 0 and (.required_checks_unread != true) then
            "no required status checks on \(.repo.default_branch): a PR without checks would look green" else empty end),
          # GitHub leaves these two settings out for some readers, such as the App's
          # read token with policy.read_as "app": null says nothing, so it is no gap.
          (if .repo.allow_auto_merge == false then "auto-merge is disabled" else empty end),
          (if .dependabot_config == false then "no .github/dependabot.yml" else empty end),
          (if .alerts.status == "disabled" then "Dependabot alerts are disabled" else empty end),
          (if $idle >= $p.inactivity_warn_days then
            "no commits on \(.repo.default_branch) for \($idle) days: GitHub disables scheduled workflows after 60"
          else empty end),
          (if .repo.delete_branch_on_merge == false then "merged branches are not deleted" else empty end),
          $notes[]
        ],
        hygiene_notes: $notes
      }
    | . + {findings: findings}
    | . + {tasks: tasks($r; $owner; $app), features: features($r; $owner; $app; $p)}
    | [.ci_failing[] | select(.path | startswith("dynamic/dependabot/") | not) | .name] as $red
    | .ci_head as $head
    | .dependabot_prs |= map(. + {auto_merge: auto_merge_rule($p; $red; $head)})
  end]
}
| .shared_updates = (.repos | shared_updates)
