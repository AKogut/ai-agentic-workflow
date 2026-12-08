include "ideas" {search: "./"};
include "verdicts" {search: "./"};

def rank:
  if .role == "ci-doctor" then 0
  elif .role == "upgrade-reviewer" then 1
  elif .lane == "follow-up" then 2
  elif .lane == "task" and (.auto | not) then 3
  elif .lane == "feature" then 4
  else 5 end;

def order: sort_by(rank, .repo // "", .number // 0, .key // "");

def doctors($r):
  [(.ci_failing // [])[] | select(.latest_run.id != null)
    | {role: "ci-doctor", repo: $r, workflow: .name, path, run: .latest_run.id, url: .latest_run.url,
       cause: (.cause.kind // "unknown"), writes: false,
       why: (if .latest_run.conclusion == "startup_failure" then
               "GitHub refused to start its latest run, which left no log: the main session reads its file and the repository's Actions settings"
             elif (.path // "") | test("^\\.github/workflows/[A-Za-z0-9._-]+\\.ya?ml$") then null
             else "no workflow file in .github/workflows: the main session reads it itself with ./scripts/failed-log.sh" end)}];

def majors($r; $shared):
  [(.dependabot_prs // [])[]
    | select(.semver == "major" and (.ready_to_merge or (.belongs_with // []) != []))
    | select(.bump == null or ((.bump.package + "@" + .bump.to) | IN($shared[]) | not))]
  | group_by([.number] + (.belongs_with // []) | min)
  | map({role: "upgrade-reviewer", key: "\($r)#\(map(.number) | min)", package: null, to: null,
         prs: map({repo: $r, number, url, fingerprint: major_fingerprint($r)}), writes: false});

def fixers($r; $mode):
  (if $mode == "sweep" then
     [(.kogut_prs // [])[] | select(.needs | IN("fix-ci", "answer", "refresh"))
       | {role: "fixer", lane: "follow-up", repo: $r, number, url, needs, auto: false, writes: true}]
   else [] end)
  + (if $mode == "analyze" then [] else
       [(.tasks // [])[] | select(.needs == "start")
         | {role: "fixer", lane: "task", repo: $r, number, url, needs, auto, writes: true}]
       + [(.features // [])[] | select(.needs | IN("plan", "build"))
         | {role: "fixer", lane: "feature", repo: $r, number, url, needs, auto: false, writes: (.needs == "build")}]
     end);

def scouts:
  .policy as $policy | .limit as $limit
  | [.repos[]
      | (if .enabled | not then "takes no features: policy.feature.repos does not name it"
         elif .held then "on hold"
         elif ($policy | type) != "object" then "policy.ideas is not set"
         elif .missing then .missing
         elif .error then .error
         else null end) as $why
      | (if $why == null then [ideas_room(.open; $policy), 10] | min else 0 end) as $room
      | {role: "scout", repo: .name, room: $room, writes: false,
         why: ($why // (if $room == 0 then "\(.open) ideas are open, the most policy.ideas allows" else null end))}]
  | {run: [.[] | select(.why == null) | del(.why)], waiting: [.[] | select(.why != null) | del(.room)], limit: $limit};

if .mode == "ideas" then scouts else
.mode as $mode | .holds as $holds | .busy as $busy | .limit as $limit
| [(.shared_updates // [])[] | "\(.package)@\(.to)"] as $shared
| [.repos[] | select(.error | not)] as $repos
# Each PR of an upgrade review carries its fingerprint. A review whose every PR
# has a verdict recorded under that fingerprint within policy.verdict_days is
# reused, in `reused`, and starts no reviewer (verdicts.jq).
| (.verdicts // []) as $store | .verdict_days as $days | clock as $now
| (if $mode == "tasks" then [] else
     [(.shared_updates // [])[]
       | {role: "upgrade-reviewer", key: "\(.package)@\(.to)", package, to, writes: false}
         + ([.prs[] | select($holds[.repo] | not) | {repo, number, url, fingerprint: shared_fingerprint}] as $free
            | if $free == [] then {prs: [.prs[] | {repo, number, url}], why: "on hold"} else {prs: $free, why: null} end)]
     + [$repos[] | .name as $r | (doctors($r) + majors($r; $shared))[]
         | . + {why: (if $holds[$r] then "on hold" else .why end)}]
   end
   | map(. + {reused: (if .why == null then reuse($store; $days; $now) else null end)})) as $readers
| [$repos[] | .name as $r | fixers($r; $mode) | select(. != [])
    | if $holds[$r] then map(. + {why: "on hold"})[]
      else
        (map(select(.writes | not)) | map(. + {why: null})[]),
        (map(select(.writes)) | sort_by(rank, .number)
          | if . == [] then empty
            elif ($busy[$r] // []) != [] then map(. + {why: "a fix is in progress: \($busy[$r] | join(", "))"})[]
            else (.[0] + {why: null}), (.[1:][] | . + {why: "one writer per repository"}) end)
      end] as $fixers
| ([$fixers[] | select(.why == null)] | order) as $free
| {
    run: (([$readers[] | select(.why == null and .reused == null)] + $free[:$limit]) | order | map(del(.why, .auto, .reused))),
    waiting: (($free[$limit:] | map(. + {why: "over the limit of \($limit) per run"}))
      + [$readers[], $fixers[] | select(.why != null)] | map(del(.auto, .reused))),
    reused: ([$readers[] | .reused // empty] | sort_by(.key)),
    limit: $limit
  }
end
