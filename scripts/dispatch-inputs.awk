# Reads a workflow file and prints the inputs its workflow_dispatch declares,
# for run-workflow.sh --input: "input<TAB><name><TAB><type>" for each input, and
# "option<TAB><name><TAB><value>" for each option of a choice. An input with no
# type is a string, as GitHub has it. A file whose workflow_dispatch declares no
# inputs prints nothing.
#
#   awk -f scripts/dispatch-inputs.awk <workflow file>
#
# Inputs reach `run:` steps and `runs-on`, so only what this reads with
# certainty may reach a dispatch. It reads the plain block form, from `on:` down
# to each option, and nothing else: a flow-style map or list, an anchor, an
# alias, a tag, a tab, a quoted key, a key it does not know, a key given twice, a
# value that goes on past its line, or an option YAML could read as a boolean, a
# number, a date or null prints "line <n>: <why>" and exits 1. Of the rest of the
# file, jobs and other events included, it reads only that each top-level line
# is a plain key, so that it finds the one `on:`.

function fail(why) {
  reason = "line " NR ": " why
  failed = 1
  exit 1
}

# The text after "key:", without the spaces around it or a comment.
function bare(s) {
  sub(/^[ ]+/, "", s)
  if (s ~ /^#/) return ""
  sub(/[ ]+#.*$/, "", s)
  sub(/[ ]+$/, "", s)
  return s
}

# The key of a "key:" or "key: value" line with a plain key, or "".
function key_of(s) {
  if (s !~ /^[A-Za-z_][A-Za-z0-9_-]*:( |$)/) return ""
  return substr(s, 1, index(s, ":") - 1)
}

# A value read exactly: plain or quoted, on one line, with no escape, and plain
# only when YAML reads it as the text it shows. Sets bad to why not.
function exact(s,   q, n, v, rest) {
  bad = ""
  sub(/^[ ]+/, "", s)
  q = substr(s, 1, 1)
  if (q == "&" || q == "*" || q == "!") { bad = "an anchor, an alias or a tag"; return "" }
  if (q == "\"" || q == "'") {
    n = index(substr(s, 2), q)
    if (n == 0) { bad = "a quoted value that goes on past its line"; return "" }
    v = substr(s, 2, n - 1)
    rest = substr(s, n + 2)
    if (q == "\"" && index(v, "\\") > 0) { bad = "an escape in a quoted value"; return "" }
    if (rest !~ /^([ ]+#.*)?$/) { bad = "a quote inside a quoted value, or text after it"; return "" }
    return v
  }
  s = bare(s)
  if (s !~ plain) {
    bad = "a value kogut cannot read exactly (quote it)"
    return ""
  }
  if (tolower(s) ~ /^(true|false|yes|no|on|off|y|n|null)$/ || s ~ /^[0-9][0-9_]*([.][0-9_]*)?([eE][-+]?[0-9]+)?$/ ||
    s ~ /^0[xXoObB]/ || s ~ /^[0-9][0-9][0-9][0-9]-[0-9]/) {
    bad = "a value YAML may read as a boolean, a number, a date or null (quote it)"
    return ""
  }
  return s
}

# A value that is not read, only skipped: it has to end where it seems to.
function skippable(s,   q, i, n) {
  sub(/^[ ]+/, "", s)
  q = substr(s, 1, 1)
  if (q == "&" || q == "*" || q == "!") fail("an anchor, an alias or a tag")
  if (q == "[" || q == "{") fail("a flow-style value")
  if (q != "\"" && q != "'") return
  n = length(s)
  for (i = 2; i <= n; i++) {
    if (q == "\"" && substr(s, i, 1) == "\\") { i++; continue }
    if (substr(s, i, 1) != q) continue
    if (q == "'" && substr(s, i + 1, 1) == "'") { i++; continue }
    return
  }
  fail("a quoted value that goes on past its line")
}

function end_input() {
  if (cur == "") return
  out = out "input\t" cur "\t" type "\n" options
  cur = ""
  options = ""
}

BEGIN {
  skip = -1
  # A plain value: words of letters, digits and _ . / + @ -, one space apart,
  # starting with a letter, a digit or _.
  plain = "^[A-Za-z0-9_][A-Za-z0-9_./+@-]*( [A-Za-z0-9_./+@-]+)*$"
}

{
  line = $0
  sub(/\r$/, "", line)
  if (line ~ /^[ \t]*$/ || line ~ /^[ \t]*#/) next
  match(line, /^[ ]*/)
  n = RLENGTH
  # The lines under a key that is not read, down to the next at its level.
  if (skip >= 0) {
    if (n > skip) next
    skip = -1
  }
  text = substr(line, n + 1)

  if (n == 0) {
    if (substr(line, 1, 1) == "\t") fail("a tab")
    if (!started && line ~ /^---( +#.*)?$/) { started = 1; next }
    started = 1
    end_input()
    if (line ~ /^(---|[.][.][.])/) fail("a second YAML document")
    k = key_of(line)
    if (k == "") fail("a top-level line kogut cannot read")
    in_on = 0
    if (k == "on") {
      if (seen_on++) fail("a second on")
      rest = bare(substr(line, 4))
      if (rest ~ /^[&*!{]/) fail("on in a form kogut cannot read")
      # "on: push" or "on: [push, workflow_dispatch]" declares no inputs.
      in_on = (rest == "")
      events = -1
      on_list = 0
    }
    next
  }
  if (!in_on) next
  if (index(line, "\t") > 0) fail("a tab")

  # The events under on.
  if (events < 0) {
    events = n
    if (text ~ /^-/) on_list = 1
  }
  if (on_list) next
  if (n < events) fail("a line indented less than the events above it")
  if (n == events) {
    end_input()
    in_dispatch = 0
    k = key_of(text)
    if (k == "") fail("an event kogut cannot read")
    if (k != "workflow_dispatch") { skip = n; next }
    if (seen_dispatch++) fail("a second workflow_dispatch")
    rest = bare(substr(text, length(k) + 2))
    if (rest == "") { in_dispatch = 1; level = -1; next }
    if (rest == "null" || rest == "~" || rest == "{}") next
    fail("workflow_dispatch in a form kogut cannot read")
  }
  if (!in_dispatch) fail("a line under an event that has a value of its own")

  # workflow_dispatch takes inputs and nothing else.
  if (level < 0) level = n
  if (n < level) fail("a line indented less than the one above it")
  if (n == level) {
    end_input()
    in_inputs = 0
    k = key_of(text)
    if (k != "inputs") fail("workflow_dispatch with something other than inputs")
    if (seen_inputs++) fail("a second inputs")
    rest = bare(substr(text, 8))
    if (rest == "") { in_inputs = 1; names = -1; next }
    if (rest == "null" || rest == "~" || rest == "{}") next
    fail("inputs in a form kogut cannot read")
  }
  if (!in_inputs) fail("a line under inputs that has a value of its own")

  # One input per name.
  if (names < 0) names = n
  if (n < names) fail("a line indented less than the input names above it")
  if (n == names) {
    end_input()
    k = key_of(text)
    if (k == "") fail("an input name kogut cannot read")
    if (k in declared) fail("a second input named " k)
    if (bare(substr(text, length(k) + 2)) != "") fail("input " k " in a form kogut cannot read")
    declared[k] = 1
    cur = k
    type = "string"
    props = -1
    in_options = 0
    split("", seen)
    next
  }

  # Its properties, and the items of its options.
  if (props < 0) props = n
  if (in_options && (n > props || (n == props && text ~ /^-( |$)/))) {
    if (items < 0) items = n
    if (n != items || text !~ /^- /) fail("an option of " cur " kogut cannot read")
    v = exact(substr(text, 3))
    if (bad != "") fail(bad)
    options = options "option\t" cur "\t" v "\n"
    next
  }
  in_options = 0
  if (n != props) fail("a line indented unlike the properties of input " cur)
  k = key_of(text)
  if (k == "") fail("a property of input " cur " kogut cannot read")
  if (k in seen) fail("a second " k " in input " cur)
  seen[k] = 1
  rest = substr(text, length(k) + 2)
  if (k == "type") {
    v = exact(rest)
    if (bad != "") fail(bad)
    if (v !~ /^[a-z]+$/) fail("a type kogut does not know")
    type = v
  } else if (k == "options") {
    rest = bare(rest)
    if (rest ~ /^\[/) fail("options as a flow-style list")
    if (rest != "") fail("options in a form kogut cannot read")
    in_options = 1
    items = -1
  } else if (k == "description" || k == "default" || k == "required") {
    skippable(rest)
    skip = props
  } else {
    fail("an input property kogut does not know: " k)
  }
}

END {
  if (failed) {
    print reason
    exit 1
  }
  end_input()
  printf "%s", out
}
