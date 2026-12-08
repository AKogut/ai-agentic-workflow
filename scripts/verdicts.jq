# Upgrade verdicts kept between runs, so the same update in the same PR is
# reviewed once. agent-plan.jq reuses a verdict instead of starting a reviewer,
# and verdicts.sh records what the reviewers returned. A verdict counts only for
# the update it judged: a PR's fingerprint is what its review was about, and a
# verdict recorded for another fingerprint is not this one's.

def clock: if $ENV.KOGUT_NOW then $ENV.KOGUT_NOW | fromdateiso8601 else now end;

# The updates a Dependabot PR of the digest carries, as shared_updates in
# signals.jq reads them: the one its title names, or the ones a group lists.
def carried: if .bump then [.bump] else (.updates // []) end;

# For an update shared across repositories, a PR of shared_updates[].prs[]: the
# version that PR takes the package from. The verdict covers that package only,
# so the PR's other updates may move without it.
def shared_fingerprint: {repo, number, from};

# For a major, a Dependabot PR of the digest in $repo: every update it carries,
# since the review judged the PR as a whole. Dependabot can take a PR to a newer
# release under the same number, which changes this; a rebase does not.
def major_fingerprint($repo):
  {repo: $repo, number, updates: (carried | map({package, from, to}) | unique_by([.package, .from, .to]))};

# The fingerprint of one PR of a review in a digest ({repos, shared_updates}),
# or null when the digest does not have that PR with that update.
def fingerprint($digest; $package; $to; $repo; $number):
  if $package == null then
    [$digest.repos[]? | select(.name == $repo and .error == null) | .dependabot_prs[]?
      | select(.number == $number) | major_fingerprint($repo)]
  else
    [$digest.shared_updates[]? | select(.package == $package and .to == $to) | .prs[]?
      | select(.repo == $repo and .number == $number) | shared_fingerprint]
  end
  | first;

def string_list: type == "array" and all(.[]; type == "string");

# One PR's verdict as a reviewer returns it, and as the store keeps it.
def verdict_ok:
  type == "object" and (.repo | type) == "string" and (.number | type) == "number"
  and (.verdict | IN("merge", "owner")) and (.affected | string_list) and (.reason | type) == "string";

def judged_ts: .judged_at | if type == "string" then (try fromdateiso8601 catch null) else null end;

# The recorded verdict that covers a planned upgrade-reviewer entry, or null: a
# record of the same key, judged at most $days days before $now, with a verdict
# for every PR of the entry under the fingerprint the entry carries. A PR that
# joined the update since, or one whose fingerprint changed, sends the whole
# entry to a reviewer again. Without $days nothing is reused, and a record
# that is not what verdicts.sh writes counts for nothing.
def reuse($store; $days; $now):
  . as $e
  | if ($days | type) != "number" or $e.role != "upgrade-reviewer" or ($e.prs | length) == 0 then null
    else
      [$store[]
        | select(type == "object" and .key == $e.key and (.breaking | string_list) and (.prs | type) == "array")
        | judged_ts as $at
        | select($at != null and $at <= $now and $now - $at <= $days * 86400)
        | . as $r
        | {key: $e.key, package: $e.package, to: $e.to, judged_at: $r.judged_at, breaking: $r.breaking,
           verdicts: [$e.prs[] as $p
             | [$r.prs[] | select(verdict_ok and .repo == $p.repo and .number == $p.number
                 and .fingerprint != null and .fingerprint == $p.fingerprint)]
             | first // empty
             | {repo, number, url: $p.url, verdict, affected, reason}]}
        | select((.verdicts | length) == ($e.prs | length))]
      | max_by(.judged_at)
    end;

# A store file's name for a key: percent-encoded, so no key reaches outside the
# directory, and never hidden.
def file_name: @uri | sub("^\\."; "%2E");

# What verdicts.sh writes, from the kogut-agents workflow's result: one record
# per upgrade review that returned verdicts, each PR under the fingerprint
# $digest, the fresh snapshot's digest, gives it. A PR is recorded only when
# that fingerprint is the one the plan carried, so a PR Dependabot moved while
# it was being reviewed is not; a verdict for a PR the entry does not name is
# not recorded either. $repos are the configured repository names, and a
# reviewer that names a repository as "$owner/<name>" means <name>.
def record($digest; $repos; $owner; $now):
  (if type == "object" and (.results | type) == "array" then .
   elif type == "object" and (.result | type) == "object" and (.result.results | type) == "array" then .result
   else error("not the output of the kogut-agents workflow, nor its result") end) as $out
  | [$out.results[] | select(type == "object" and .role == "upgrade-reviewer")] as $reviews
  | ([$reviews[] | .prs[]? | objects | .repo] | unique | map(select(IN($repos[]) | not))) as $unknown
  | if $out.refused != null then {refused: $out.refused, write: [], notes: []}
    elif $unknown != [] then {unknown: $unknown, write: [], notes: []}
    else
      [$reviews[]
        | . as $e
        | (.key | tostring) as $key
        | (if (.result | type) != "object" or (.result.verdicts | type) != "array" or .result.verdicts == []
           then "the reviewer returned no verdicts"
           elif (.prs | type) != "array" or .prs == []
             or any(.prs[]; type != "object" or (.repo | type) != "string" or (.number | type) != "number")
           then "the entry's PRs are not what agent-plan.sh prints"
           elif .package == null then
             (if .to == null and ($key | test("^[A-Za-z0-9._-]+#[0-9]+$"))
                and all(.prs[]; .repo == ($key | split("#")[0]))
                and ($key | split("#")[1] | tonumber) == ([.prs[].number] | min)
              then null else "the key does not name its PRs" end)
           elif (.package | type) == "string" and (.to | type) == "string"
             and (.package | test("^[@A-Za-z0-9._/-]+$")) and (.to | test("^[A-Za-z0-9.+-]+$"))
             and $key == "\(.package)@\(.to)" then null
           else "the key does not name its update" end) as $bad
        | if $bad != null then {note: "not recorded \($key): \($bad)"}
          elif ($key | file_name | length) > 200 then {note: "not recorded \($key): the key is too long for a file name"}
          else
            [$e.prs[] as $p
              | ([$e.result.verdicts[] | select(verdict_ok)
                  | select((.repo | ltrimstr("\($owner)/")) == $p.repo and .number == $p.number)] | first) as $v
              | fingerprint($digest; $e.package; $e.to; $p.repo; $p.number) as $f
              | if $v == null then {note: "not recorded \($key) \($p.repo)#\($p.number): no verdict"}
                elif $f == null then {note: "not recorded \($key) \($p.repo)#\($p.number): the snapshot does not have it"}
                elif $p.fingerprint == null then {note: "not recorded \($key) \($p.repo)#\($p.number): the plan carried no fingerprint"}
                elif $p.fingerprint != $f then {note: "not recorded \($key) \($p.repo)#\($p.number): it changed since the plan"}
                else {pr: {repo: $p.repo, number: $p.number, fingerprint: $f, verdict: $v.verdict,
                           affected: $v.affected, reason: $v.reason}} end] as $prs
            | ($prs[] | select(.note) | {note}),
              (if any($prs[]; .pr) then
                 {name: ($key | file_name),
                  record: {key: $key, judged_at: ($now | todate),
                           breaking: (if $e.result.breaking | string_list then $e.result.breaking else [] end),
                           prs: [$prs[] | .pr // empty]}}
               else empty end)
          end]
      | {write: map(select(.name)), notes: map(.note // empty)}
    end;
