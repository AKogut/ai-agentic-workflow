def idea_kinds: ["feature", "tests", "ci", "dx", "docs", "refactor"];

def ideas_room($open; $policy):
  if ($policy | type) != "object" then 0
  else [([($policy.max_open // 0) - $open, ($policy.per_run // 0)] | min), 0] | max end;

def idea_key: (.body // "") | [scan("<!-- kogut-idea: ([a-z0-9][a-z0-9-]{1,48}) -->")[0]] | first;

def idea_problem:
  def filled($max): type == "string" and (gsub("\\s"; "") | length) > 0 and length <= $max;
  if type != "object" then "an idea is an object"
  elif (.key | type) != "string" or (.key | test("^[a-z0-9][a-z0-9-]{1,48}$") | not) then "the key is not a slug"
  elif (.title | filled(80) | not) or (.title | test("[\\n\\r]")) then "the title is not one line of up to 80 characters"
  elif (.kind | IN(idea_kinds[]) | not) then "the kind is not one of \(idea_kinds | join(", "))"
  elif (.size | IN("S", "M", "L") | not) then "the size is not S, M or L"
  elif (.why | filled(1500) | not) then "why is empty or longer than 1500 characters"
  elif (.sketch | filled(3000) | not) then "the sketch is empty or longer than 3000 characters"
  elif (.files | type) != "array" or (.files | length) > 20
    or any(.files[]; type != "string" or (test("^[A-Za-z0-9._@/+-]{1,200}$") | not)) then "files is not a list of up to 20 paths"
  elif any(.title, .why, .sketch; contains("<!--")) then "it carries an HTML comment, which would hide the rest of the issue"
  elif any(.why, .sketch; [splits("\n") | select(test("^\\s*(```|~~~)"))] | length % 2 == 1) then "it leaves a code fence open"
  elif any(.title, .why, .sketch; test("\\\\`") or (gsub("`[^`\n]*`"; "") | test("(^|[^A-Za-z0-9_])@[A-Za-z0-9]")))
    then "it mentions someone with @: a package name goes in backticks"
  else null end;

def idea_body:
  [.why,
   "**Sketch**\n\n\(.sketch)",
   (if .files == [] then empty else "**Files**\n\n\(.files | map("- `\(.)`") | join("\n"))" end),
   "Kind: \(.kind). Size: \(.size).",
   "<sub>An idea from kogut, the maintenance agent. To ask for it, add the label `kogut-feature`: kogut answers with a plan, and builds nothing until you approve it. To drop the idea, close this issue.</sub>\n<!-- kogut-idea: \(.key) -->"]
  | map(sub("\\s+$"; "")) | join("\n\n");

def ideas_plan($existing; $policy; $app):
  if type != "array" then error("the ideas must be a list") else . end
  | [$existing[] | select(.author.login | IN($app, "\($app)[bot]", "app/\($app)"))
      | {number, open: ((.state // "") | ascii_downcase == "open"), key: idea_key}] as $mine
  | ([$mine[] | select(.open)] | length) as $open
  | ideas_room($open; $policy) as $room
  | (if ($policy | type) != "object" then "policy.ideas is not set"
     else "no room: \($open) of at most \($policy.max_open // 0) ideas are open, and at most \($policy.per_run // 0) go out per run" end) as $full
  | reduce .[] as $idea ({post: [], skipped: []};
      ($idea | idea_problem) as $problem
      | ($idea | if type == "object" then .key else null end) as $key
      | {key: $key, title: ($idea | if type == "object" then .title else null end)} as $id
      | ([$mine[] | select(.key != null and .key == $key)] | first) as $was
      | if $problem != null then .skipped += [$id + {why: $problem}]
        elif $was != null then .skipped += [$id + {why: "already proposed as #\($was.number)"}]
        elif any(.post[]; .key == $key) then .skipped += [$id + {why: "a second idea with the same key"}]
        elif (.post | length) >= $room then .skipped += [$id + {why: $full}]
        else .post += [{key: $key, title: $idea.title, body: ($idea | idea_body)}] end)
  | . + {open: $open, room: $room};
