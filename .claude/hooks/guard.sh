#!/usr/bin/env bash
# A PreToolUse hook for every Claude Code session in this repository: kogut's
# own runs and development sessions alike. The permission rules in
# .claude/settings.json match the start of a command. This hook reads all of
# it, and every path a file tool is given, and refuses a call that would:
#
# - put a secret in front of the model: .env, the App's key, gh's token, an SSH
#   key, the keychain. The scripts that need one read it themselves and never
#   print it, so the model never has to;
# - mint a token in the model's shell, or print one from the environment;
# - send a read to a host that is not GitHub's API, through `gh api`, whose
#   read-only form runs without asking, or write through it with a flag spelled
#   so that the permission rules take the call for a read;
# - change these rules or this hook without the owner saying yes: such a call
#   is turned into a permission prompt, even where a rule would allow it.
#
# Claude Code passes the call as JSON on stdin. Exit 0 with no output leaves the
# decision to the permission rules; exit 2 refuses the call and shows stderr to
# the model. Any other exit would let the call through, so every failure here
# exits 2. tests/guard.sh checks it.
# The single-quoted strings are regular expressions, and their $ is literal.
# shellcheck disable=SC2016
set -uo pipefail

refuse() {
  echo "kogut guard: $*" >&2
  exit 2
}

# A permission prompt, whatever the rules say, with the reason shown in it.
ask() {
  jq -cn --arg why "kogut guard: $*" \
    '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "ask", permissionDecisionReason: $why}}'
  exit 0
}

command -v jq >/dev/null || refuse "jq is not installed, so this call cannot be checked"
input="$(cat)" || refuse "could not read the tool call"
tool="$(jq -er '.tool_name' <<<"$input" 2>/dev/null)" || refuse "the tool call is not the JSON Claude Code sends"
field() { jq -r --arg k "$1" '.tool_input[$k] // empty | strings' <<<"$input"; }

# Whether a text names a file that holds a secret or a credential. .env.example
# is the template in the repository and holds none. Case is ignored here and in
# is_rules, because a Mac's disk ignores it: .ENV opens .env.
names_secret() {
  local text
  text="${1//.env.example/}"
  grep -Eiq '(^|[^[:alnum:]_-])\.env(rc)?([^[:alnum:]_-]|$)' <<<"$text" ||
    grep -Eiq '\.(pem|p12|pfx)([^[:alnum:]_-]|$)|private[-_]key' <<<"$text" ||
    grep -Eiq '\.config/(kogut|gh)([^[:alnum:]_-]|$)|hosts\.yml|\.ssh/|id_(rsa|ecdsa|ed25519)|\.netrc|\.git-credentials|Library/Keychains' <<<"$text" ||
    grep -Eiq '(~|\$HOME|\$\{HOME\}|/Users/[^/[:space:]]+)/\.(npmrc|config([^[:alnum:]_-]|$))' <<<"$text"
}

# Whether a path is one of the files that say what an agent may run.
is_rules() { grep -Eiq '(^|/)\.claude/(settings(\.local)?\.json|hooks/)' <<<"$1"; }

# The part of a command the shell runs. The body of a quoted heredoc (<<'EOF' or
# <<"EOF") is text, such as a commit message, so it is left out, unless the
# command pipes it on or has a shell or an interpreter that could run it. An
# unquoted heredoc expands $(...) and backticks, so it stays.
shell_text() {
  local stripped
  stripped="$(awk -v q="'" '
    BEGIN { re = "<<-?[ \t]*(" q "[A-Za-z_][A-Za-z0-9_]*" q "|\"[A-Za-z_][A-Za-z0-9_]*\")" }
    tag != "" { line = $0; sub(/^\t+/, "", line); if (line == tag) tag = ""; next }
    { print }
    match($0, re) && $0 !~ /\|[ \t]*\\?[ \t]*$/ { tag = substr($0, RSTART, RLENGTH); gsub(/[^A-Za-z0-9_]/, "", tag) }
  ' <<<"$1")"
  if grep -Eq '(^|[^[:alnum:]_./-])(sh|bash|zsh|dash|ksh|fish|eval|source|exec|python[0-9.]*|node|deno|bun|perl|ruby|php|osascript|xargs|jq)([^[:alnum:]_-]|$)|(^|[;&|(`[:space:]])\.[[:space:]]' <<<"$stripped"; then
    printf '%s\n' "$1"
  else
    printf '%s\n' "$stripped"
  fi
}

# `gh api` takes a whole URL, or --hostname, and sends its request there, so even
# its read-only form could carry data out in a path: GitHub API paths only. The
# ask rules in .claude/settings.json know a write by a method or field flag with a
# space before it, so a flag written another way (-iXPUT, "-X") would run as a
# read: it is refused, and the same call written plainly gets its prompt.
#
# The command is read as the shell reads it, word by word, because a flag's value
# can come anywhere: a filter (--jq, -q, --template, -t) is not the request, and
# what follows its value is. A quoted text with `gh api` in it, such as what
# `bash -c` runs, is not taken apart: there a URL anywhere is refused.
#
# One grep and one awk read the whole command: a process per line took a command
# of 1,000 lines past the hook's 10-second timeout, and a hook that times out
# refuses nothing. The command's newlines go through as carriage returns, so a
# quoted text over several lines stays one word.
api_word='([^[:space:];|&<>'\''"\]|'\''[^'\'']*'\''|"([^"\]|\\.)*"|\\.)+'
api_token="[[:space:]]*([0-9]*[<>]+&[0-9-]+|&>+|[0-9]*>[|]|$api_word|[;|&])"
check_api() {
  local answer
  answer="$(printf '%s' "$1" | LC_ALL=C tr '\n' '\r' | LC_ALL=C grep -oE "$api_token" | LC_ALL=C awk -v q="'" '
    function found(what) { answer = what; exit }
    BEGIN { answer = "fine"; quoting = "[\"" q "\\\\`$(){}]" }
    {
      raw = $0
      word = raw
      sub(/^[ \t\r]+/, "", word)
      if (word ~ /^\\\r$/) next
      if (substr(raw, 1, length(raw) - length(word)) ~ /\r/) in_call = takes = 0
      if (word ~ /^([;|&]|[0-9]*[<>]+&[0-9-]+|&>+|[0-9]*>[|])$/) {
        if (word ~ /^[;|&]$/) in_call = takes = 0
        next
      }
      gsub(/\\\r/, "", word)
      gsub(quoting, "", word)
      if (word ~ /(^|[^[:alnum:]_-])gh[ \t\r]+api([ \t\r]|$)/) {
        if (word ~ /:\/\/|--hostname/) found("host")
        if (word ~ /[ \t\r]-i+[XfF]/) found("flag")
        next
      }
      if (in_call < 2) {
        if (word ~ /(^|\/)gh$/) in_call = 1
        else if (in_call == 1 && word == "api") in_call = 2
        else if (word !~ /^-/) in_call = 0
        next
      }
      if (takes == "filter") { takes = 0; next }
      if (word ~ /:\/\//) if (word !~ /^(--(jq|template)=|-i*[qt])/) found("host")
      if (takes == "value") { takes = 0; next }
      if (word ~ /^--hostname/) found("host")
      if (word ~ /^(-i*[XfF]|--(method|field|raw-field|input)(=|$))/ &&
        raw !~ /^[ \t\r]* -([XfF]|-(method|field|raw-field|input))/) found("flag")
      if (word ~ /^(--(jq|template)|-i*[qt])$/) takes = "filter"
      else if (word ~ /^(--(header|preview|method|field|raw-field|input|cache)|-i*[HpXfF])$/) takes = "value"
    }
    END { print answer }')"
  case "$answer" in
    fine) ;;
    host) refuse "gh api takes a GitHub API path here, not a URL or another host" ;;
    flag) refuse "write gh api's method and field flags plainly, with a space before each (-X PUT, -f a=b), so the permission rules see them" ;;
    *) refuse "this command could not be checked for gh api calls" ;;
  esac
}

check_command() {
  local cmd="$1" run
  run="$(shell_text "$cmd")"
  names_secret "$cmd" &&
    refuse "this command names a file that holds a secret (.env, a private key, gh's or kogut's config, SSH keys, the keychain). The scripts that need one read it themselves."
  grep -Eq 'gh[[:space:]]+auth[[:space:]]+token|--show-token|gh[[:space:]]+auth[[:space:]]+status.*[[:space:]]-t([[:space:]]|$)' <<<"$cmd" &&
    refuse "printing a GitHub token is not allowed"
  grep -Eq '(^|[^[:alnum:]_-])security[[:space:]]+(find-(generic|internet)-password|dump-keychain|export)' <<<"$cmd" &&
    refuse "reading the keychain is not allowed"
  if grep -Eq 'lib\.sh' <<<"$cmd" && grep -Eq 'kogut_(app_(token|read_token|jwt|key)|read_env)' <<<"$cmd"; then
    refuse "tokens are minted inside the scripts under scripts/, never in the model's shell"
  fi
  grep -Eq '\$\{?(GH_TOKEN|GITHUB_TOKEN|GH_ENTERPRISE_TOKEN|NODE_AUTH_TOKEN|NPM_TOKEN|DISCORD_WEBHOOK[A-Z_]*)' <<<"$cmd" &&
    refuse "a token's or a webhook's variable is not for the model to read"
  grep -Eq '(^|[;&|(`[:space:]])printenv([;&|)`[:space:]]|$)|(^|[;&|(`][[:space:]]*)env[[:space:]]*($|[;&|)`])' <<<"$run" &&
    refuse "printing the environment is not allowed"
  # `env: ` is an object key or a label, never jq's env builtin.
  # sed writes in full before grep -q reads: in a pipe, grep's exit at its first
  # match would cut sed off, and pipefail would turn that match into a miss.
  if grep -Eq '(^|[^[:alnum:]_-])jq([[:space:]]|$)' <<<"$run" &&
    grep -Eq '\$ENV|(^|[^[:alnum:]_.$-])env([^[:alnum:]_]|$)' \
      <<<"$(sed -E 's/(^|[^[:alnum:]_.$-])env:([[:space:]]|$)/\1\2/g' <<<"$run")"; then
    refuse "jq's env and \$ENV print the environment, which is not allowed"
  fi
  check_api "$run"
  if grep -Eiq '\.claude/(settings(\.local)?\.json|hooks)' <<<"$cmd" &&
    grep -Eq '>|(^|[[:space:];&|(])(tee|mv|cp|rm|ln|chmod|chown|truncate|dd|install|patch|ed)([[:space:]]|$)|(sed|perl|ruby)[[:space:]]+(-[[:alnum:]]*[[:space:]]+)*-[[:alnum:]]*i|python|node' <<<"$cmd"; then
    ask "this command may change what an agent can run without asking; only the owner approves that"
  fi
}

check_paths() {
  local path
  for path in "$@"; do
    [ -n "$path" ] || continue
    names_secret "$path" &&
      refuse "$path holds a secret. The scripts that need it read it themselves."
  done
  return 0
}

case "$tool" in
  # Monitor runs a command as Bash does, and the app's terminal types one into
  # the owner's own shell.
  Bash | Monitor | mcp__terminal__run_in_terminal)
    jq -e '.tool_input.ws == null' <<<"$input" >/dev/null ||
      refuse "a socket sends to a host of its own, which is not allowed"
    check_command "$(field command)"
    ;;
  Read | Grep)
    check_paths "$(field file_path)" "$(field path)" "$(field glob)"
    ;;
  Edit | Write | NotebookEdit)
    check_paths "$(field file_path)" "$(field notebook_path)"
    if is_rules "$(field file_path)$(field notebook_path)"; then
      ask "this edit changes what an agent can run without asking; only the owner approves that"
    fi
    ;;
esac
exit 0
