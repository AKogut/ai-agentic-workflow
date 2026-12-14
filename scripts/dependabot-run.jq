# Reduces the title of each Dependabot Updates run to the update it names, for
# collect.sh, so that the title itself never reaches the snapshot. GitHub titles
# such a run "<ecosystem> in <directory> for <package>[, <package> ...] - Update
# #<n>", for example "npm_and_yarn in /examples/reporter-smoke/wdio9 for
# css-what - Update #1788038609". A security update names one package; a
# version update names one or more.
#
#   jq -f scripts/dependabot-run.jq <runs file>
#
# The input is collect.sh's runs of one workflow, {"<id>": [run, ...]}, each run
# with its `title`. Each run gets `update`, {ecosystem, directory, packages}, in
# place of the title, or null when the title is not of that form or names
# anything outside plain characters. The directory is "/" for the root, as
# Dependabot writes it ("/" or "/."), and has no trailing slash otherwise.

def update:
  (capture("^(?<ecosystem>[a-z_]+) in (?<directory>/[A-Za-z0-9._@/-]*) for (?<packages>[A-Za-z0-9._@/~, -]+) - Update #[0-9]+$") // null)
  | if . == null then null
    else {
      ecosystem,
      directory: (.directory | if . == "/" or . == "/." then "/" else rtrimstr("/") | rtrimstr("/.") end),
      packages: (.packages | split(", "))
    }
    | if (.packages | length) > 0 and all(.packages[]; test("^[A-Za-z0-9._@/~-]+$")) and (.directory | test("\\.\\.") | not)
      then . else null end
    end;

map_values(map(.update = ((.title // "") | if type == "string" then update else null end) | del(.title)))
