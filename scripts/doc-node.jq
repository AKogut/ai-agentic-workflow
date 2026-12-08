# Reduces documents to the Node.js majors they state as requirements, which is
# all collect.sh keeps of them. A repository's files are untrusted input, so no
# text of theirs reaches the snapshot, a report or an issue: only these numbers,
# next to the path the file was listed under.
#
# A requirement is a floor or a line: "Node.js 24+", "Node 22.12+", "Node >= 22",
# "Node ≥ 26.0", "Node 22.18 or later", "Node 22 and up", "Node 22.x", or a
# shields.io badge such as badge/node-%3E%3D26.0. A bare "Node 24" is left out,
# because prose names old lines on purpose ("moved from Node 24"), and so are
# a Docker tag (node:26), a package (@types/node 26+) and a CI key
# (node-version: 24). Majors below 10 are not Node lines anyone states today,
# and leaving them out keeps a Kubernetes "node 1.31+" out too.
#
# A statement on a line that names .nvmrc or .node-version speaks for the pin
# (`pin`): "Node.js 22.12+ (pinned in .nvmrc)" says what the pin is, which a
# line about a supported floor does not.
#
# Input: [{path, text}]. Output: [{path, node: [{major, pin}]}], only the files
# that state one, each statement once.

def node_word: "(?<![a-z0-9_/@.-])node(?:\\.?js)?[*_`\\s]*(?:version\\s+)?";

def requirement_patterns: [
  # A floor: Node >= 22, Node ≥ 26.0.
  node_word + "(?:>=|≥|=>)\\s*v?(?<m>[1-9][0-9])(?![0-9])",
  # A floor: Node.js 24+, Node 22.12+.
  node_word + "v?(?<m>[1-9][0-9])(?:\\.(?:[0-9]+|x)){0,2}[*_`]*\\+",
  # A floor in words: Node 22.18 or later, Node.js 22 and up.
  node_word + "v?(?<m>[1-9][0-9])(?:\\.[0-9]+){0,2}[*_`]*\\s+(?:or|and)\\s+(?:later|newer|higher|above|up|greater)(?![a-z])",
  # A line: Node 22.x.
  node_word + "v?(?<m>[1-9][0-9])\\.x(?![a-z0-9])",
  # A badge: img.shields.io/badge/node-%3E%3D26.0-..., badge/node-26.14-...
  "img\\.shields\\.io/badge/node(?:\\.?js)?-(?:%3e%3d|%e2%89%a5|>=|≥|v)?(?<m>[1-9][0-9])(?:\\.[0-9x]+){0,2}(?:%2b|\\+)?-"
];

# Every form names node, so a line without it is skipped before the patterns run.
def statements:
  split("\n")[] | select(ascii_downcase | contains("node")) as $line
  | ($line | test("\\.nvmrc|\\.node-version"; "i")) as $pin
  | requirement_patterns[] as $re
  | $line | match($re; "gi") | .captures[] | select(.name == "m" and .string != null)
  | {major: (.string | tonumber), pin: $pin};

[.[] | select((.path | type) == "string" and (.text | type) == "string")
  | {path, node: ([.text | statements] | unique_by([.major, .pin]))}
  | select(.node != [])]
