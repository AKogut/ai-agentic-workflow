# Reduces each pending changeset to what it releases, for collect.sh.
#
# Input: [{text, at}], a changeset's text (null when it could not be read) and
# the date of the last commit that touched it.
# Output: [{added_at, releases}], where releases is [{package, bump}], one per
# package with its highest bump, read from the frontmatter: [] for an empty
# changeset, which releases nothing, and null when the frontmatter is not
# exactly what changesets writes.
#
# Repository text is untrusted, so a line of the frontmatter counts only when
# it is a package name npm would publish, quoted or not, and a bump of major,
# minor or patch. A file with any other line there, or with no frontmatter, is
# read as nothing (null), and the summary below the frontmatter is never looked
# at. No other text leaves here.

def npm_name: length <= 214 and test("^(@[a-z0-9~-][a-z0-9._~-]*/)?[a-z0-9~-][a-z0-9._~-]*$");

# The lines between the opening --- and the closing one, or null.
def frontmatter:
  if type != "string" then null
  else gsub("\r\n"; "\n") | split("\n")
    | (map(test("^\\s*$")) | index(false)) as $start
    | if $start == null or (.[$start] | test("^---[ \t]*$") | not) then null
      else .[$start + 1:] as $rest
        | ($rest | map(test("^---[ \t]*$")) | index(true)) as $end
        | if $end == null then null else $rest[:$end] end
      end
  end;

def release_line:
  capture("^[ \t]*(?:'(?<a>[^']*)'|\"(?<b>[^\"]*)\"|(?<c>[^'\"\\s:]+))[ \t]*:[ \t]*(?<bump>major|minor|patch)[ \t]*$")
  | {package: (.a // .b // .c), bump}
  | select(.package | npm_name);

def releases:
  frontmatter
  | if . == null then null
    else [.[] | select(test("\\S")) | [release_line]] as $read
      | if any($read[]; length != 1) then null
        else [$read[][0]] | group_by(.package)
          | map(max_by(.bump | {patch: 1, minor: 2, major: 3}[.])) end
    end;

def date: if type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$") then . else null end;

map({added_at: (.at | date), releases: (.text | releases)})
