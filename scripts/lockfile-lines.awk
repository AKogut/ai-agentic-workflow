# Prints the lines of one lockfile that a search matched, each with the entry it
# belongs to, for repo.sh grep --lockfiles: "<path>:<line>:<text> (in <entry>)",
# the text without its indent. A search for a transitive dependency is after
# the entry: the line "css-what: 6.2.2" alone does not say that cheerio-select
# 2.1.0 is what asks for it.
#
#   { <line numbers, one per line>; echo --; <the lockfile's text>; } |
#     awk -v path=<its path in the repository> -f scripts/lockfile-lines.awk
#
# Which line opens an entry depends on the file's name:
#   pnpm-lock.yaml       a key two spaces in that ends the line: a package, a
#                        snapshot or an importer (a workspace project, and "."
#                        the root project)
#   package-lock.json,   a key four spaces in that opens an object: under
#   npm-shrinkwrap.json  "packages", "node_modules/<name>", a workspace's path,
#                        or "" for the root project
#   yarn.lock            a key at the start of the line
# A top-level key ends the entry before it; in pnpm-lock.yaml a section, such as
# overrides, names the lines it holds itself. A line that opens an entry, or
# that comes before any, prints without one. Any other file name is refused.

BEGIN {
  kind = path
  sub(/^.*\//, "", kind)
  if (kind == "pnpm-lock.yaml") kind = "pnpm"
  else if (kind == "yarn.lock") kind = "yarn"
  else if (kind == "package-lock.json" || kind == "npm-shrinkwrap.json") kind = "npm"
  else {
    print "lockfile-lines.awk: not a lockfile: " path > "/dev/stderr"
    failed = 1
    exit 1
  }
}

# The line numbers come first, up to "--".
!reading {
  if ($0 == "--") reading = 1
  else want[$0 + 0] = 1
  next
}

{ n++ }

kind == "pnpm" {
  if ($0 ~ /^[^ ]/) {
    # A section, such as overrides or importers, is the entry of its own lines
    # until a key two spaces in opens one.
    entry = ($0 ~ /^[^ #][^ ]*:$/) ? substr($0, 1, length($0) - 1) : ""
    at = n
  } else if ($0 ~ /^  [^ ]/ && $0 ~ /:( \{\})?$/ && $0 !~ /: [^{]/) {
    entry = $0
    sub(/^ +/, "", entry)
    sub(/:( \{\})?$/, "", entry)
    gsub(/^'|'$/, "", entry)
    if (entry == ".") entry = "the root project"
    at = n
  }
}

kind == "npm" {
  if ($0 ~ /^  ?[^ ]/) entry = ""
  else if ($0 ~ /^    "[^"]*": \{$/) {
    entry = $0
    sub(/^    "/, "", entry)
    sub(/": \{$/, "", entry)
    if (entry == "") entry = "the root project"
    at = n
  }
}

kind == "yarn" {
  if ($0 ~ /^[^ #].*:$/) {
    entry = $0
    sub(/:$/, "", entry)
    if (entry !~ /, /) gsub(/^"|"$/, "", entry)
    at = n
  }
}

n in want {
  text = $0
  sub(/^[ \t]+/, "", text)
  print path ":" n ":" text (entry != "" && at != n ? " (in " entry ")" : "")
}

END { if (failed) exit 1 }
