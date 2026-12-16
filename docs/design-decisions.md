# Design decisions

Each decision below shaped kogut, with the reason for it. The rules themselves are in [CLAUDE.md](../CLAUDE.md), the threats they answer are in [SECURITY.md](../SECURITY.md), and what led to each rule is in [history.md](history.md).

## How it runs

| Decision | Why |
|---|---|
| Runs locally in Claude Code, on demand | It runs on my Claude subscription and needs no API key or server. A permission hook answers every prompt, so a run finishes without me. |
| A daily digest without the model | kogut only works when it is started, so a draft whose hold date had passed once sat unnoticed for six days. A launchd job posted each repository's state every morning with `jq`, spending no tokens and changing nothing on GitHub. On 9 Dec 2026 I took it off launchd, because I want kogut to do nothing on its own: `daily.sh` now posts the digest when I run it. |
| Unattended merges for one narrow tier | Five `@types/node` patches should not wait for me to come back at a given hour. A job with no model, on launchd until 9 Dec 2026 and since then run by me, merges patches to direct dev dependencies past the cooldown, when the title and Dependabot's own commit metadata both say so, the default branch is green and CI has judged its head. I gave up reviewing those, knowingly: a bad patch that outlasts the cooldown and passes CI lands without anyone looking. |
| Bash, `gh` and `jq`, no runtime dependencies | The work is API calls and JSON. The scripts stay compatible with the bash 3.2 that ships with macOS. |
| Code is read from `origin`, never the working copy | A working copy may be on any branch with any local edits. |
| An update is judged once a week | On 8 Dec 2026 six of ten upgrade reviewers judged again what the day before had judged, the same updates in the same PRs, and spent most of 750k tokens. A verdict is now kept with a fingerprint of what it judged and reused for a week while the same PRs carry the same update. Anything else sends the update to a reviewer again, and a reused verdict is checked like a fresh one before a merge. |

## How it is kept in check

| Decision | Why |
|---|---|
| Approvals are permission prompts | A sentence in a prompt can be argued with. An `ask` rule in the harness cannot. |
| A GitHub App instead of my token | The history shows what the agent did and what I did. The App holds only the permissions kogut needs and cannot bypass a ruleset. |
| Reading as the App is an opt-in | My login carries the admin bypass, and over SSH `gh` cannot reach the keychain. A read-only token of the App has neither problem but reads only what I granted, so a section it cannot read says so instead of reading it another way. |
| A stop switch in code, not in a note | When I work in a repository, kogut stays out. `hold.sh` makes every writing script refuse it, and a damaged switch holds everything rather than nothing. |
| kogut watches itself, but never its permissions | A fix PR here can change kogut's scripts and skill, which I review like any fix. No kogut PR may change a `.claude/settings.json`, a hook, an agent or a workflow, nor the `allowed-tools` or hooks of a skill, here or anywhere: what an agent may run, what checks it, which tools it has and how many start are mine to set, by hand. |
| Agents prepare in parallel, one session acts | Several tasks at once save my time, but an agent that acts on its own would spend my approval. The planner and a saved workflow decide in code what runs at once, agents run with `dontAsk`, a reviewer reads each diff, and one session acts. |
| Features need a plan I approved | A feature takes judgement, so it goes through its own lane: a plan on the issue, code only after my label, and a draft PR that CI alone has run. It stays small enough to review, and I merge it. |

## How it handles what it reads

| Decision | Why |
|---|---|
| Logs are read for a name, never carried | A log is untrusted text, so `run-cause.sh` reduces it to a signature's name from a table of real failures, and nothing else reaches the snapshot, a report or an issue. A forged signature can cost one retry at most. |
| Every failed job is read, within a fixed cost | A run is explained only when each of its failed jobs is. `run-cause.sh` reads the annotations of every failed job, then logs up to 6 MB a run, and never takes one job's text as the cause of another's. |
| Docs are read for numbers, never carried | A README is untrusted text, so `doc-node.jq` reduces each document to the Node majors it states as requirements, and only the file's path and those numbers reach the snapshot, a report or an issue. Four repositories said Node 22 or 24 while `.nvmrc` said 26; a line that names the pin file must match it, and any other is a floor, stale only above the pin or outside `engines`. |
| A workflow GitHub refuses to start is its own finding | A refused run (`startup_failure`) has no jobs and no log, and on `pull_request_target` it never reaches the default branch, so ephemeral-k8s-test-envs' Dependabot auto-merge was refused for three days without a word in the report. kogut reads such a workflow's runs on every branch and flags two refusals in a row, or one left for a day, that use the default branch's file or span two branches. It offers no retry, which would be refused the same way. |
| Merged work waits a week for a release, then asks for one | flakemetry merged a reporter fix with its changeset, and nothing reached npm until a version PR was cut by hand, while a consumer kept the old reporter. kogut flags changesets left 7 days (`policy.release_warn_days`) with no version PR open, and in a repository without changesets, features and fixes left as long since the latest GitHub release. Docs, CI, tests and dependency chores never ask for a release, and a repository that never released has nothing to judge. A version PR publishes packages, so kogut may prepare one and only the owner merges it. Where a release is only a milestone and nothing waits for one, as in a test suite nobody installs, `policy.release_ignore` turns the watch off, so the finding does not become an issue nobody will act on. |
| Secrets go by age, and only by age | GitHub gives a secret's name and date, never its value or expiry. kogut warns at 80 days, says the secret may have expired, and leaves rotating it to me. |

## How it changes code

| Decision | Why |
|---|---|
| A conflict is settled by a merge, not a second PR | A commit on top of a branch cannot settle a conflict with its base. kogut merges the base into the branch as one commit the branch fast-forwards to, regenerates the lockfile, and the checks and the diff cover what the PR holds against the base. |
| Fix commits built through the API | No git credentials on disk. The script checks that GitHub's tree hashes to the staged one, so the PR holds exactly the diff that was shown. |
