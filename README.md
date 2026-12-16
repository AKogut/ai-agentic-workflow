<p align="center">
  <img src=".github/assets/social-preview.png" alt="kogut, a repository maintenance agent built on Claude Code: reviews Dependabot PRs, diagnoses red CI and opens fixes as its own GitHub App" width="100%">
</p>

<h1 align="center">kogut</h1>

<p align="center">
  <b>An AI maintenance agent for my GitHub portfolio, built on Claude Code.</b><br>
  Code makes every decision that needs no judgement, the model judges only what code can't, and every write goes through a script that checks the rules again. It runs unattended: a permission hook answers every prompt and refuses the critical ones.
</p>

<p align="center">
  <a href="https://github.com/AKogut/ai-agentic-workflow/actions/workflows/ci.yml"><img src="https://github.com/AKogut/ai-agentic-workflow/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="./tests/run.sh"><img src="https://img.shields.io/badge/policy_checks-1000%2B-brightgreen.svg" alt="Policy checks: 1000+"></a>
  <a href="https://docs.claude.com/en/docs/claude-code/overview"><img src="https://img.shields.io/badge/built_with-Claude_Code-D97757?logo=claude&logoColor=white" alt="Built with Claude Code"></a>
  <a href="./scripts"><img src="https://img.shields.io/badge/shell-bash_%2B_jq-4EAA25?logo=gnubash&logoColor=white" alt="Shell: bash + jq"></a>
  <a href="./.gitleaks.toml"><img src="https://img.shields.io/badge/secrets-gitleaks-blue.svg" alt="Secrets: gitleaks"></a>
  <a href="./LICENSE"><img src="https://img.shields.io/badge/license-MIT-green.svg" alt="License: MIT"></a>
</p>

<p align="center">
  <a href="#results">Results</a> ·
  <a href="#how-it-works">How it works</a> ·
  <a href="#agents-in-parallel">Agents in parallel</a> ·
  <a href="#security-model">Security model</a> ·
  <a href="#design-decisions">Design decisions</a> ·
  <a href="#getting-started">Getting started</a> ·
  <a href="#commands">Commands</a>
</p>

---

**kogut** keeps the seven repositories of my test-automation portfolio up to date and green, its own included. It reviews Dependabot pull requests, including the breaking changes that hide behind green CI. It works out why a workflow is red, keeps one issue per finding, opens fix PRs under its own GitHub App identity and posts a report for every repository to its own Discord channel. It has maintained my portfolio since 30 October 2026.

## Results

What kogut did from 30 Oct to 15 Dec 2026, as counted by `/kogut progress`:

| **104** | **105** | **48** | **64** | **1013** |
|:---:|:---:|:---:|:---:|:---:|
| Dependabot PRs merged | fix and feature PRs opened, 104 merged on my approval | issues filed, 24 closed once the finding was gone | workflows watched across 7 repositories | policy checks on every PR |

Over the same weeks 483 Dependabot alerts were closed across the seven repositories, by kogut's merges and fixes and by mine, and none is open.

## Highlights

- **Deterministic core, model at the edges.** 47 bash and jq scripts collect state, apply the merge gate and carry out every action. The model is called in only for what needs judgement: release notes read against the code, and the cause of a red workflow.
- **Guardrails the model cannot argue with.** Approvals are permission rules in the harness (`allow`, `ask`, `deny`), not sentences in a prompt. The merge policy is tested code, so a persuasive PR body cannot talk the agent past a blocker.
- **Its own identity, with least privilege.** kogut writes as the GitHub App `kogut-agent[bot]`, which is on no ruleset's bypass list. Every token it writes with lasts an hour and covers one repository, and its history stays apart from mine.
- **Built for hostile input.** Release notes, PR bodies and CI logs are treated as untrusted. A log is reduced to the name of a known failure before anything is stored, and Discord posts go out with mentions off.
- **A team of agents, planned in code.** One main agent hands the reading to others in parallel: a doctor per red workflow, a reviewer per upgrade, a fixer per PR or task, and a reviewer for every change. A planner in code decides who gets what, and only the main session acts.
- **Tested like production code.** Policy checks run with the clock pinned, alongside ShellCheck, a gitleaks scan of the full history and required checks on a protected `main`.
- **No infrastructure.** No server, no API key and no cloud runner. It runs in a local Claude Code session on my subscription, and only when I start it: nothing runs on a schedule.

## Why

Seven repositories, 64 workflows and a weekly stream of Dependabot PRs are more upkeep than one person keeps up with by hand. The costly failures are the quiet ones:

- a scheduled workflow that GitHub switched off
- a nightly report that has been red for a week
- a major bump whose CI is green while the code it breaks is not exercised

A bot that merges whatever is green would miss all three. kogut splits the work instead: **code decides everything that needs no judgement, and the model judges only what code can't.**

## What it caught on its first run

| Repository | Finding | Why "CI is green" was not enough |
|---|---|---|
| [flakemetry](https://github.com/AKogut/flakemetry) | OpenTelemetry v3 arrived as four Dependabot PRs, each of them green. v3 removes `@opentelemetry/sdk-trace-base`, which `packages/sdk` imports in three places. | Each PR passes on its own because `sdk-trace-base` stays on 2.x. kogut read the release notes, searched the code and held all four back until a migration lands. |
| [restful-booker-api-testing](https://github.com/AKogut/restful-booker-api-testing) | `main` and the nightly report had been red for a week. | The cause was external: the hosted platform was unreachable, while the same suite passed against the dockerized target. The fix is a change of target, not of code. |
| [mobile-task-manager-automation](https://github.com/AKogut/mobile-task-manager-automation) | The nightly E2E run had quietly stopped. | GitHub disables scheduled workflows after 60 days without activity. A disabled workflow produces no failures, so nothing was red. |

## How it works

```mermaid
flowchart LR
  subgraph det["Code: deterministic, tested"]
    direction TB
    collect["collect.sh<br/>PRs, checks, workflow runs,<br/>rulesets and alerts via gh"]
    signals["signals.jq<br/>merge gate · failure streaks ·<br/>causes · hygiene · cooldowns"]
    collect --> signals
  end
  subgraph judge["Model: judgement only"]
    direction TB
    majors["Major bumps<br/>release notes vs. code usage"]
    ci["Red workflows<br/>cause and smallest fix"]
  end
  signals --> majors & ci
  majors & ci --> report["Report"]
  report --> terminal["Terminal"]
  report --> notify["notify.sh"] --> discord["Discord<br/>one channel per repository"]
  majors --> merge["merge-dependabot.sh<br/>merged by kogut-agent[bot]"]
  signals --> issues["issues.sh<br/>one issue per finding,<br/>closed once it is gone"]
  ci --> fix["open-fix-pr.sh<br/>PR by kogut-agent[bot],<br/>merged by me"]
```

1. **Collect.** [`collect.sh`](scripts/collect.sh) reads every watched repository with `gh` in about 25 seconds, without a model: open PRs and their checks, each workflow's run history, the workflows GitHub refuses to start on any branch, required checks, Dependabot alerts, the age of Actions secrets, the Node pin, the Node versions the docs state, reduced to numbers, whether the social preview is older than its page, and the changesets or the changes since the latest release that wait to ship.
2. **Decide.** [`signals.jq`](scripts/signals.jq) reduces that state to signals, and the merge gate lives there. A Dependabot PR is ready only when every required check has passed, it is mergeable, it is not behind its base, everything it newly locks is past a three-day cooldown and no other Dependabot PR carries part of the same release (`vitest` in one, `@vitest/coverage-v8` in another). A fix for a critical or high alert skips the cooldown, and the rest of its group does not.
3. **Judge.** The model works only where judgement is needed. For a major bump it reads the release notes and searches the code for what changed. For a red workflow it reads the failure, classifies the cause as external, regression, dependency, infra or flaky, and proposes the smallest fix. Agents do this reading in parallel, one per red workflow and one per upgrade.
4. **Act.** Every write goes through a script that checks the rules again. [`merge-dependabot.sh`](scripts/merge-dependabot.sh) merges only what the gate calls ready, pinned to the commit it judged and never with `--admin`. [`run-workflow.sh`](scripts/run-workflow.sh) retries, restarts or re-enables a workflow where the rules say so, and retries the failed run of a red Dependabot PR once per head. A permission hook approves each call and refuses a short critical list.
5. **Remember.** [`issues.sh`](scripts/issues.sh) keeps one GitHub issue per finding, under a stable key. A run updates the issue instead of opening a duplicate, and closes it once the finding is gone, so the issue list is kogut's memory between runs.
6. **Fix.** [`fix-start.sh`](scripts/fix-start.sh) opens a worktree, the model makes the smallest change there, and [`open-fix-pr.sh`](scripts/open-fix-pr.sh) scans it with gitleaks and opens it as `kogut-agent[bot]`. Follow-ups take the PR to green, and a conflict gets its base merged in. I merge.
7. **Report.** Each repository gets one block in the terminal and in its own Discord channel. When I run the daily job, a digest per repository and a summary across all of them go out as well, without the model.

Each repository gets a report on every run, even when nothing needs doing, so a quiet channel means kogut did not run rather than that all is well. An excerpt from a real run:

> **🟡 ai-flaky-test-triage**<br>
> **kogut would merge:** [#210](https://github.com/AKogut/ai-flaky-test-triage/pull/210) (vite 8.3.4 → 8.3.5, patch, checks green)<br>
> **CI:** main is green. Isolated failures in the last 30 runs: CI 1/30, Dependabot Updates 1/30. That is below the threshold, so kogut did not investigate them.<br>
> …

## Work it takes on

| Lane | Started by | What kogut does | Who merges |
|---|---|---|---|
| **Sweep** `/kogut` | me, on demand | merges what the gate calls ready, retries or re-enables workflows, keeps the issues, posts the reports | kogut, only what the gate in code calls ready |
| **Fix** `/kogut fix` | me, naming the problem | the smallest change, as a PR from a worktree | me |
| **Task** `kogut-task` | my label on an issue | maintenance or a migration: a PR, or an answer on the issue | me |
| **Feature** `kogut-feature` | my label, then `kogut-plan-approved` | a plan first, code only after I approve it, as a draft PR that only CI runs, in the five repositories `policy.feature.repos` names | me |
| **Ideas** `/kogut ideas` | me, on demand | a scout per repository in the feature lane proposes a few ideas as `kogut-idea` issues | nothing to merge: my `kogut-feature` label sends one to the feature lane |
| **Daily job** `./scripts/daily.sh` | me, on demand (off launchd since 9 Dec 2026) | the unattended patch tier, then the digest, with no model | the job, within that tier |

kogut also takes on two kinds of its own issues without a label: critical and high alerts that no open Dependabot PR fixes, along with medium ones Dependabot says it cannot update, and a major bump that needs a migration. I still merge every PR kogut opens.

## Agents in parallel

`/kogut` is one main agent that hands the reading to a team of agents running in parallel, without letting them step on each other or act on their own.

```mermaid
flowchart LR
  plan["agent-plan.sh<br/>who gets what, in code"]
  wf["kogut-agents workflow<br/>checks the plan again,<br/>a few agents at once"]
  subgraph agents["Agents · permissionMode: dontAsk"]
    direction TB
    d["kogut-ci-doctor<br/>one per red workflow"]
    u["kogut-upgrade-reviewer<br/>one per major or shared update"]
    s["kogut-scout<br/>ideas, on demand"]
    f["kogut-fixer<br/>follow-ups, tasks, features"] --> r["kogut-reviewer<br/>reads each diff"]
  end
  main["kogut, the main session<br/>merges, retries, dry runs,<br/>reports"]
  owner(["permission hook<br/>approves, refuses the critical"])
  plan --> wf --> agents --> main --> owner
```

| Agent | Takes on | Gives back | Can edit |
|---|---|---|---|
| [`kogut-ci-doctor`](.claude/agents/kogut-ci-doctor.md) | a red workflow on a default branch | the cause, the evidence, the smallest fix, whether a retry helps | no |
| [`kogut-upgrade-reviewer`](.claude/agents/kogut-upgrade-reviewer.md) | a major, majors split across PRs, or one update in several repositories | the breaking changes, and per PR `merge` or `owner` with what is affected | no |
| [`kogut-scout`](.claude/agents/kogut-scout.md) | one repository in the feature lane, with `/kogut ideas` | a few ideas, each with why, a sketch and the files it would touch | no |
| [`kogut-fixer`](.claude/agents/kogut-fixer.md) | a kogut PR that is red, has my review or conflicts; a task; a feature | a change in a worktree, a comment, an answer or a plan | its own worktree |
| [`kogut-reviewer`](.claude/agents/kogut-reviewer.md) | each change a fixer left | what would make me reject it | no |

- **The planner decides, in code.** [`agent-plan.jq`](scripts/agent-plan.jq) gives every red workflow with a file in `.github/workflows/` a doctor and every major or shared update a reviewer. Fixers get at most one piece of work that writes per repository, because two writers would fight over a lockfile and a base, and `policy.parallel_agents` caps them per run. Held repositories wait.
- **An update is judged once.** After the workflow, [`verdicts.sh`](scripts/verdicts.sh) records each upgrade verdict with a fingerprint of what was judged: where each PR takes a shared update from, or every update a major's PR carries. For a week (`policy.verdict_days`) the planner reuses it instead of starting a reviewer, as long as the same PRs carry the same update ([`verdicts.jq`](scripts/verdicts.jq)). A PR that joins, or one Dependabot moves to a newer release, sends the update to a reviewer again, and a reused verdict is checked like a fresh one.
- **A saved workflow starts the agents.** [`kogut-agents.js`](.claude/workflows/kogut-agents.js) takes the plan as its input, checks every entry again, and runs at most a few agents at once. Each review starts as soon as its fixer is done.
- **Agents prepare, they never act.** Every role runs with `permissionMode: dontAsk`, so a call an `ask` rule covers is refused, not asked, and in auto mode, where the session's mode overrides theirs, my permission hook denies them instead. Only the fixer edits, in its own worktree, and the reviewer reads the change itself through [`fix-diff.sh`](scripts/fix-diff.sh), not the fixer's account of it.
- **One session acts.** The main session reads every diff with the reviewer's findings, runs the real calls and reports them. Nothing waits for me.
- **kogut cannot change its own agents.** A kogut PR that touches `.claude/settings.json`, `.claude/hooks/`, `.claude/agents/` or `.claude/workflows/`, or puts a link in their place, is refused before anything leaves the machine. So is one that changes the `allowed-tools` or hooks of a skill.

## Security model

kogut reads text written by strangers. Dependabot copies upstream release notes into its PRs verbatim, and CI logs can contain anything. The design assumes that text is hostile.

- **Least privilege.** [`.claude/settings.json`](.claude/settings.json) allows only read-only commands and the kogut scripts. Merges, PRs, issue changes, `git push`, a `gh api` call that writes and a `curl` that sends data are `ask` rules: my permission hook approves them for the main session, denies them to kogut's agents, and refuses a short critical list outright (a force-push, a deleted repository, secrets, `--admin`, a lifted hold). Repository edits and `gh pr merge --admin` are denied. The model calls no other host itself: registry lookups go through [`registry.sh`](scripts/registry.sh), which fixes the host and checks the package name.
- **Its own identity.** The GitHub App can write code, PRs, issues and workflow files, run workflows and dismiss Dependabot alerts in the repositories it watches, and nothing else. A script that writes refuses to run without the App's token rather than fall back to mine, and each token carries only what its one action needs: `issues: write` to file an issue, `contents` and `pull_requests` to merge, `workflows` only when the change touches a workflow. Reads can use a read-only App token too, as an opt-in.
- **A guard on every call.** A hook, [`guard.sh`](.claude/hooks/guard.sh), reads each command and path before it runs, in every Claude Code session in this repository, kogut's agents included. It refuses anything that would show the model a secret (`.env`, the App's key, `gh`'s token, SSH keys, the keychain, the environment), mint a token in the model's shell, or send a `gh api` read to another host, and it turns any edit of the permission rules, or of itself, into a prompt my permission hook refuses. [Tests](tests/guard.sh) cover each rule.
- **Policy in code.** The model can hold a PR back but cannot merge past a blocker, and the rules are covered by [tests](tests/run.sh).
- **Secrets stay local.** Discord webhooks live in a gitignored `.env` the model may not read, and the App's private key lives outside the repository with mode 600. [`notify.sh`](scripts/notify.sh) never prints a URL.
- **Updates never run locally.** Dependabot branches run only in GitHub's CI. A lockfile is regenerated in lockfile-only mode: no `node_modules`, no lifecycle scripts, no pnpmfile hooks.
- **A stop switch.** [`hold.sh`](scripts/hold.sh) makes every script that writes refuse a repository, and a switch that cannot be read holds them all. It stops kogut and nothing else: since 16 Dec 2026 flakemetry merges its own routine Dependabot updates with a daily workflow of its own, on hold or not.
- **`main` is protected.** Pull requests only, squash merges, and CI must pass first: lint, policy tests, the guard's tests and a gitleaks scan of the full history. Every portfolio repository uses the same ruleset.
- **Pinned actions.** Every action in the portfolio's CI is pinned to a full commit SHA, so a moved tag never reaches a runner, and a CI run from an outside contributor waits for my approval.

The full threat table is in [SECURITY.md](SECURITY.md).

## Design decisions

| Decision | Why |
|---|---|
| Runs locally in Claude Code, on demand | It runs on my Claude subscription and needs no API key or server. A permission hook answers every prompt, so a run finishes without me. |
| Approvals are permission prompts | A sentence in a prompt can be argued with. An `ask` rule in the harness cannot. |
| A GitHub App instead of my token | The history shows what the agent did and what I did. The App holds only the permissions kogut needs and cannot bypass a ruleset. |
| Agents prepare in parallel, one session acts | An agent that acts on its own would spend my approval. Code decides what runs at once, a reviewer reads each diff, and one session acts. |
| Unattended merges for one narrow tier | Patches to direct dev dependencies past the cooldown merge without my review of each, whenever I run the daily job, with no model. I gave up reviewing those knowingly: a bad patch that outlasts the cooldown and passes CI lands without anyone looking. |
| Logs are read for a name, never carried | A log is untrusted text, so it is reduced to a signature's name from a table of real failures, and nothing else reaches a report or an issue. |

The full list, grouped by theme, is in [docs/design-decisions.md](docs/design-decisions.md).

## Tech stack

| Layer | Tools |
|---|---|
| Agent runtime | Claude Code: a skill for the procedure, five agent roles, a saved workflow, permission rules and a permission hook |
| Logic and actions | bash 3.2, `jq`, `gh` (REST and GraphQL), `curl`, `openssl` for the App's JWT |
| GitHub | a GitHub App with installation tokens narrowed per action, rulesets, Dependabot |
| Scheduling | none since 9 Dec 2026: kogut runs only when I start it. `digest-schedule.sh` can still put the daily job on launchd |
| Reporting | Discord webhooks: one channel per repository and one for the summary |
| Quality | a policy test runner with a pinned clock, ShellCheck, gitleaks and GitHub Actions |

## Getting started

Requires [Claude Code](https://docs.claude.com/en/docs/claude-code/overview), an authenticated [`gh`](https://cli.github.com/), `jq`, `curl`, `openssl` and [`gitleaks`](https://github.com/gitleaks/gitleaks), plus, for lockfile fixes, `npm`, the Node release each repository pins and the `pnpm` version its `packageManager` names.

```sh
git clone https://github.com/AKogut/ai-agentic-workflow.git && cd ai-agentic-workflow
```

The committed [`kogut.config.json`](kogut.config.json) is the one I run, so change it before you go on:

- `owner` and `repos`, each with the path of a local clone, which kogut reads the code from;
- `app.slug` and `app.homepage`, since the name of a GitHub App is unique and `kogut-agent` is taken;
- `app.id` to `null`. While it holds an id, `app.sh` says the App is already registered and stops;
- `policy.feature.repos` and `policy.release_ignore`, which name my repositories.

Then:

```sh
cp .env.example .env              # one Discord webhook per repository, and one for the summary if wanted
./scripts/notify.sh --check       # checks every webhook without posting
./scripts/app.sh manifest         # opens the form that registers the GitHub App kogut acts as
./scripts/app.sh convert <code>   # stores the App, with the code GitHub redirects back with
./scripts/app.sh check            # once it is installed: a token for every repository
claude                            # then run /kogut analyze
```

An App registered by hand is stored with `./scripts/app.sh import <id>`.

Every command is described under [Commands](#commands). To run kogut from any directory:

```sh
kogut() { (cd ~/GitHub/ai-agentic-workflow && claude "/kogut $*"); }
```

Several sessions can work in the repository at once. Each one starts in its own worktree with `claude --worktree <name>`, and the main working copy stays on `main`. Run state (`.kogut/`) and the webhooks (`.env`) are always the main working copy's, so every session shares one snapshot, one outbox and one lock per repository for fixes. The first script that runs in a worktree links its `.kogut` there, however the worktree was made.

A run finishes without me because a `PermissionRequest` hook in my own `~/.claude/settings.json` answers the prompts. It is per machine and not in this repository: without it, each script that writes asks before it runs.

## Commands

### In a Claude Code session

`/kogut` is the only skill, and its first word picks the mode. A mode that takes `[repo ...]` covers every repository in [`kogut.config.json`](kogut.config.json) when none is named, and an unknown name stops the run.

| Command | What it does | Writes on GitHub |
|---|---|---|
| `/kogut [repo ...]` | The sweep. Collects the state, hands the reading to agents, merges the Dependabot PRs the gate calls ready, retries or restarts workflows where the rules allow, follows up kogut's own PRs, takes on labelled tasks and features, keeps one issue per finding, posts each repository's report to Discord and prints it | yes |
| `/kogut analyze [repo ...]` | The same reading, with the agents that only read, printed in the terminal. Nothing is merged, opened or posted | no |
| `/kogut fix <repo> <what>` | One fix in one repository: a worktree, the smallest change, a gitleaks scan, and a PR opened by `kogut-agent[bot]` for me to merge | a PR |
| `/kogut tasks [repo ...]` | Only the issues I labelled: a `kogut-task` becomes a PR or an answer, a `kogut-feature` gets a plan, and a plan I approved with `kogut-plan-approved` gets built as a draft PR. One writer per repository, at most `policy.parallel_agents` (3) at once | PRs and comments |
| `/kogut ideas [repo ...]` | A scout reads each repository in the feature lane and proposes up to `policy.ideas.per_run` (2) ideas as `kogut-idea` issues, while fewer than `policy.ideas.max_open` (3) are open there. An idea is never built until I label it `kogut-feature` | issues |
| `/kogut progress [--days N \| --since YYYY-MM-DD] [repo ...]` | What kogut did over a window, 7 days by default, next to what I did. Code does every count | no |

### Labels

I steer kogut on GitHub with labels, and only a label I added counts.

| Label | On | What it means |
|---|---|---|
| `kogut-task` | an issue | Maintenance or a migration for kogut to take on, as a PR or as an answer |
| `kogut-feature` | an issue | A feature request: kogut posts a plan and builds nothing yet |
| `kogut-plan-approved` | the same issue, after the latest plan | kogut may build that plan, as a draft PR that only CI runs |
| `kogut-idea` | an issue kogut opened | An idea from `/kogut ideas`. It approves nothing: `kogut-feature` turns it into a request |
| `kogut` | an issue kogut opened | A finding kogut tracks and closes once it is gone |

### Scripts I run by hand

| Command | What it does |
|---|---|
| `./scripts/app.sh manifest` | Opens the form that registers the GitHub App kogut acts as |
| `./scripts/app.sh convert <code>` | Stores the App after GitHub redirects back from that form |
| `./scripts/app.sh import <id> [<pem>]` | Stores an App registered by hand |
| `./scripts/app.sh check` | Mints a token for every watched repository, says where the App is not installed and what reading as the App would lack |
| `./scripts/notify.sh --check` | Checks every Discord webhook without posting |
| `./scripts/notify.sh --channels` | Names the repositories that have a webhook |
| `./scripts/hold.sh on [repo ...] [--reason <text>]` | The stop switch: every script that writes on GitHub refuses a held repository. No name holds them all |
| `./scripts/hold.sh off [repo ...]` | Lifts a hold. Only I run it: the permission hook refuses it to a session |
| `./scripts/hold.sh status [repo ...]` | Shows what is on hold and why |
| `./scripts/digest-schedule.sh install [HH:MM]` | Puts the daily job on launchd, at 09:00 by default, with a catch-up at login and every hour |
| `./scripts/digest-schedule.sh run` | Runs the daily job once, now, even if it ran today. It works only while the job is installed: otherwise run `./scripts/daily.sh` |
| `./scripts/digest-schedule.sh status` | Shows whether the job is installed and when it last ran |
| `./scripts/digest-schedule.sh uninstall` | Takes the job off launchd |
| `./scripts/daily.sh [--catch-up HH:MM]` | The daily job itself: the unattended merges, then the digest, with no model. I run it by hand |
| `./scripts/digest.sh [--dry-run] [repo ...]` | Posts each repository's state to its channel, and the summary when no repository is named. `--dry-run` prints instead |
| `./scripts/collect.sh [repo ...]` | Reads the repositories and prints the signals, saving the snapshot to `.kogut/state.json` |
| `./scripts/progress.sh [--days N \| --since YYYY-MM-DD] [--json] [repo ...]` | The progress report without a session |

### Scripts kogut runs

Every action kogut takes is one of these calls, and the others prepare one or only read. Each script that writes on GitHub checks the rules again first, writes as `kogut-agent[bot]` unless it says otherwise, refuses a repository on hold, and takes `--dry-run` to print what it would do.

| Command | What it does |
|---|---|
| `merge-dependabot.sh <repo> <pr> [<pr> ...] [--major] [--head <sha>]` | Merges Dependabot PRs of one repository, each only if the gate in `signals.jq` calls it ready, pinned to the commit that was judged. A major needs `--major` and a call of its own. Never `--admin` |
| `auto-merge.sh` | The unattended tier, run by the daily job: patches to direct dev dependencies past the cooldown, at most one per repository per day |
| `dependabot-command.sh <repo> <pr> <rebase\|recreate>` | Posts `@dependabot rebase` or `recreate` where the rules name it, once per head commit. Under my login, because Dependabot refuses an App |
| `run-workflow.sh <repo> <workflow file> <rerun\|dispatch\|enable>` | Retries a red workflow's failed jobs, starts it at the current head, or turns a disabled one back on, as `action` in the signals says. One that takes inputs starts only with an `--input` |
| `run-workflow.sh <repo> <workflow file> dispatch --pr <n>` | Runs a workflow on the branch of a Dependabot or kogut PR, for a check the PR does not get. The PR must be past its cooldown |
| `run-workflow.sh <repo> <workflow file> dispatch [--pr <n>] --input <name>=<value>` | Passes an input to either dispatch, only a choice input the workflow file declares at the ref it starts, with a value among the options it lists. `--input` may be given once per input |
| `run-workflow.sh <repo> <workflow file> rerun --pr <n>` | Retries the failed run of a red PR of Dependabot's or kogut's, only a run `retry` names and only once per head, and never one of a workflow that deploys to Pages |
| `issues.sh [repo ...]` | Opens, updates and closes kogut's issues, one per finding |
| `fix-start.sh <repo> <slug>` | Starts a fix: a worktree at the default branch, one per repository at a time |
| `fix-start.sh <repo> --pr <number> [--refresh]` | Starts a follow-up to one of kogut's PRs. `--refresh` merges the base in, for a PR in conflict |
| `fix-start.sh <repo> <slug> --discard` | Removes a fix that will not be opened |
| `fix-lockfile.sh <repo> <slug> [<dir>]` | Regenerates a lockfile in the fix worktree in lockfile-only mode, with scripts and hooks off and npm on the Node the repository pins, and prints the releases younger than the cooldown |
| `fix-diff.sh <repo> <slug>` | Prints the change a fix holds, for the reviewer, without touching the worktree |
| `open-fix-pr.sh <repo> <slug> [--workflows] [--task <issue>]` | Scans the change with gitleaks and opens it as a PR. `--workflows` is needed for a change under `.github/workflows/` |
| `open-fix-pr.sh <repo> <slug> --feature <issue>` | Opens a feature as a draft PR, only for a plan I approved, within the size limits and never touching a workflow |
| `update-fix-pr.sh <repo> <slug> [--workflows]` | Pushes a follow-up commit to one of kogut's PRs, fast-forward only, and says on the PR what changed. Up to `policy.followup_limit` (3) times, 8 for a feature |
| `update-fix-pr.sh <repo> <slug> --comment-only` | Answers on the PR without a commit |
| `pr-feedback.sh <repo> <pr>` | Prints my review comments on a kogut PR that are still unanswered |
| `task-reply.sh <repo> <issue> [--plan]` | Answers a task on its issue, or posts a feature's plan |
| `agent-plan.sh <sweep\|analyze\|tasks\|ideas> [--state \| repo ...]` | Prints which agents a run starts and what waits, as `agent-plan.jq` decides, and the upgrade verdicts it reused instead of starting a reviewer |
| `verdicts.sh record <workflow output>` | Keeps the upgrade reviewers' verdicts in `.kogut/verdicts/`, each PR under a fingerprint of the update it judged, for the next plan to reuse. Local only: it writes nothing on GitHub |
| `propose-ideas.sh <repo>` | Opens the ideas `ideas.jq` lets through as `kogut-idea` issues |
| `dismiss-alert.sh <repo> <package> <manifest> --reason <r> --comment <text> [--severe]` | Dismisses one package's Dependabot alerts with a recorded reason, only when I ask. Never a critical one, and a high one only with `--severe` |
| `prune-branches.sh <repo> [<branch> ...]` | Deletes the named branches, each only if its tip is exactly the head of a merged PR. With `--dry-run` and no names it lists the candidates |
| `failed-log.sh <repo> <run-id> [context-lines]` | Prints the error annotations and log lines of a failed run, for a diagnosis |
| `run-cause.sh <repo> <run-id>` | Reduces a failed run to the name of a known failure, which is all `collect.sh` keeps |
| `releases.sh new <before> <after>` | Lists the releases only the newer lockfile locks. `releases.sh published <days>` dates them on npm |
| `registry.sh <npm\|rubygems> <package> [<version>]` | What npm or RubyGems says about one package (latest version, release dates, deprecation), with the host fixed: the model's only way to ask a registry |
| `repo.sh <repo> <grep\|show\|ls\|log> ...` | Reads a watched repository's local clone at its default branch, without checking anything out. `grep` leaves lockfiles out; `grep --lockfiles` searches only them and names the package or workspace project each line belongs to |

## Project structure

```
.claude/
  skills/kogut/SKILL.md       the procedure /kogut follows: the judgement half
  agents/                     ci-doctor, upgrade-reviewer, scout, fixer and reviewer, run in parallel
  workflows/kogut-agents.js   runs the planned agents, a few at once, a reviewer per change
  settings.json               what the model may run, must ask for, never runs
  hooks/guard.sh              checks every tool call: no secrets, no tokens, no other hosts
scripts/                      the deterministic half: collection, policy and every action
tests/run.sh                  policy tests against fixed snapshots, with the clock pinned
tests/guard.sh                a case for each rule of the guard
docs/                         design decisions, and the history of every capability
kogut.config.json             watched repositories, policy numbers, and whom kogut reads as
```

| Area | Scripts |
|---|---|
| Collect and decide | [`collect.sh`](scripts/collect.sh), [`signals.jq`](scripts/signals.jq), [`releases.sh`](scripts/releases.sh), [`registry.sh`](scripts/registry.sh), [`run-cause.sh`](scripts/run-cause.sh), [`causes.jq`](scripts/causes.jq), [`doc-node.jq`](scripts/doc-node.jq), [`changeset.jq`](scripts/changeset.jq), [`dependabot-run.jq`](scripts/dependabot-run.jq) |
| Act on GitHub | [`merge-dependabot.sh`](scripts/merge-dependabot.sh), [`auto-merge.sh`](scripts/auto-merge.sh), [`run-workflow.sh`](scripts/run-workflow.sh), [`dispatch-inputs.awk`](scripts/dispatch-inputs.awk), [`dependabot-command.sh`](scripts/dependabot-command.sh), [`dismiss-alert.sh`](scripts/dismiss-alert.sh), [`dismiss.jq`](scripts/dismiss.jq), [`prune-branches.sh`](scripts/prune-branches.sh) |
| Issues, tasks and features | [`issues.sh`](scripts/issues.sh), [`issues.jq`](scripts/issues.jq), [`agent-plan.sh`](scripts/agent-plan.sh), [`agent-plan.jq`](scripts/agent-plan.jq), [`verdicts.sh`](scripts/verdicts.sh), [`verdicts.jq`](scripts/verdicts.jq), [`task-reply.sh`](scripts/task-reply.sh), [`feature.jq`](scripts/feature.jq), [`feature-state.jq`](scripts/feature-state.jq), [`ideas.jq`](scripts/ideas.jq), [`ideas-out.jq`](scripts/ideas-out.jq), [`propose-ideas.sh`](scripts/propose-ideas.sh) |
| Fixes | [`fix-start.sh`](scripts/fix-start.sh), [`fix-lockfile.sh`](scripts/fix-lockfile.sh), [`fix-diff.sh`](scripts/fix-diff.sh), [`open-fix-pr.sh`](scripts/open-fix-pr.sh), [`update-fix-pr.sh`](scripts/update-fix-pr.sh), [`pr-feedback.sh`](scripts/pr-feedback.sh) |
| Reports | [`notify.sh`](scripts/notify.sh), [`digest.sh`](scripts/digest.sh), [`digest.jq`](scripts/digest.jq), [`summary.jq`](scripts/summary.jq), [`progress.sh`](scripts/progress.sh), [`progress.jq`](scripts/progress.jq) |
| Operations | [`daily.sh`](scripts/daily.sh), [`digest-schedule.sh`](scripts/digest-schedule.sh), [`hold.sh`](scripts/hold.sh), [`app.sh`](scripts/app.sh), [`lib.sh`](scripts/lib.sh), [`repo.sh`](scripts/repo.sh), [`lockfile-lines.awk`](scripts/lockfile-lines.awk), [`failed-log.sh`](scripts/failed-log.sh) |

## Development

```sh
git config core.hooksPath .githooks   # gitleaks scans every commit
./tests/run.sh                        # 1000+ policy checks
./tests/guard.sh                      # the guard's rules
shellcheck scripts/*.sh tests/*.sh .githooks/pre-commit .claude/hooks/*.sh
```

See [CONTRIBUTING.md](CONTRIBUTING.md) for the ground rules.

## Documentation

| Document | What is in it |
|---|---|
| [CLAUDE.md](CLAUDE.md) | The layout and the rules, as every session reads them |
| [SKILL.md](.claude/skills/kogut/SKILL.md) | The procedure the model follows when `/kogut` runs |
| [SECURITY.md](SECURITY.md) | The threat table: each risk and the control that answers it |
| [docs/design-decisions.md](docs/design-decisions.md) | Every design decision and the reason for it |
| [docs/history.md](docs/history.md) | Why each rule exists, by number |
| [CONTRIBUTING.md](CONTRIBUTING.md) | Development setup and the rules a change is reviewed against |

## The portfolio it maintains

| Repository | What it is |
|---|---|
| [flakemetry](https://github.com/AKogut/flakemetry) | OpenTelemetry-native test intelligence: test observability, explainable flaky-test detection and AI root-cause analysis |
| [ai-flaky-test-triage](https://github.com/AKogut/ai-flaky-test-triage) | An AI triage layer for CI test failures, evaluated against a hand-labelled golden dataset and a non-LLM baseline |
| [ephemeral-k8s-test-envs](https://github.com/AKogut/ephemeral-k8s-test-envs) | Per-pull-request test environments on Kubernetes, with sharded API suites and a teardown the pipeline proves |
| [mobile-task-manager-automation](https://github.com/AKogut/mobile-task-manager-automation) | A React Native app tested with Appium, XCUITest and Espresso behind one CI/CD pipeline |
| [playwright-ecommerce-framework](https://github.com/AKogut/playwright-ecommerce-framework) | A layered Playwright and TypeScript E2E framework with a multi-browser CI matrix and Allure reporting |
| [restful-booker-api-testing](https://github.com/AKogut/restful-booker-api-testing) | API test automation for a Spring Boot microservices system, with Zod contract validation and property-based tests |
| [ai-agentic-workflow](https://github.com/AKogut/ai-agentic-workflow) | kogut itself, watched like the others. No kogut PR may change what an agent is allowed to run |

Features and ideas go to the five that `policy.feature.repos` names. I keep `ephemeral-k8s-test-envs` to maintenance only, and kogut builds no features into its own policy code.

## Milestones

<details>
<summary>Everything shipped so far, from a read-only report to a team of agents</summary>

- [x] **Analysis:** `/kogut analyze`, a read-only report
- [x] **Discord:** a channel per repository
- [x] **Hygiene baseline:** required checks, auto-merge, Dependabot config and alerts in every watched repository
- [x] **Merging:** Dependabot PRs merged through a script that re-checks the policy itself
- [x] **Fixes:** prepared in a worktree, opened as a PR by `kogut-agent[bot]` and merged by me
- [x] **Identity:** a GitHub App, so the agent's work and mine stay apart in the history
- [x] **Issues:** one issue per finding, updated every run and closed once the finding is gone
- [x] **Follow-up:** kogut takes its own PRs to green and answers review comments
- [x] **Tasks:** issues I label `kogut-task` become PRs, within maintenance and migrations
- [x] **Parallel work:** several tasks at once, one writer per repository, and I merge the PRs
- [x] **Features:** an issue I label gets a plan first, code only after I approve it, CI as the only runner, and I merge
- [x] **Lockfile fixes:** `overrides` for transitive alerts that Dependabot cannot fix, with the lockfile regenerated in lockfile-only mode
- [x] **Security fixes first:** a Dependabot PR that fixes a critical or high alert skips the cooldown
- [x] **Dependabot commands:** stuck Dependabot PRs get `@dependabot rebase` or `recreate`, under my login, because Dependabot refuses an App
- [x] **Progress:** `/kogut progress`, what kogut did over a window next to what I did
- [x] **Workflow runs:** a retry, a run at the current head, a workflow turned back on, or a run on a PR's branch, by `kogut-agent[bot]`
- [x] **Daily digest:** each repository's state in its channel whenever I run the daily job, without the model
- [x] **Node runtime:** each repository's Node pin checked against Node's release schedule and its own `engines`
- [x] **Alert dismissals:** one package's alerts dismissed with a recorded reason, only when I ask, and never a critical one. A sweep, the digest and the summary propose the low alerts Dependabot cannot update
- [x] **Old secrets:** an Actions secret old enough that it may have expired gets an issue, from its name and date alone
- [x] **Causes of a red workflow:** known failures recognised in code, so infrastructure can be retried past the streak and a refused token never is
- [x] **Pruning branches:** a branch goes only when its tip is exactly the head of a PR merged into the default branch, and only the ones I name
- [x] **Hold:** a stop switch per repository, in code, that fails closed
- [x] **Unattended merges:** patches to direct dev dependencies past the cooldown, without me and without the model
- [x] **One review across repositories:** an update that arrives in several repositories at once is judged once and reported together
- [x] **Daily summary:** one message across every repository: what waits for me, what is red, what the cooldown holds and until when
- [x] **Its own repository:** kogut watches `ai-agentic-workflow` too, and no kogut PR may change what an agent is allowed to run
- [x] **Cooldown for kogut's PRs:** a kogut PR whose lockfile takes in a release younger than three days waits, like a Dependabot PR
- [x] **Reading as the App:** an opt-in that takes my login, and its admin bypass, out of every read
- [x] **Refreshing its own PRs:** a kogut PR in conflict gets the base merged in, by a commit the branch fast-forwards to
- [x] **Agents in parallel:** a fixer per task and a reviewer per change, started by a saved workflow, preparing only, with every write made from one session
- [x] **One agent, a team behind it:** the sweep hands red workflows to doctors, upgrades to reviewers, and follow-ups and labelled tasks to fixers, all planned in code
- [x] **Unattended:** a permission hook answers every prompt, refuses the critical ones and kogut's own agents, so a run finishes without me
- [x] **Ideas:** a scout per repository proposes ideas as issues, and only my label sends one to the feature lane
- [x] **Worktrees for parallel sessions:** each session works in its own worktree, and all of them share one run state
- [x] **Pages deploys:** a workflow that deploys to GitHub Pages is never retried, on the default branch or on a PR, because a retry uploads a second artifact; on the default branch it is started afresh
- [x] **Retrying a red Dependabot PR:** the failed run of a red Dependabot PR is retried once per head, when the failure does not come from the update
- [x] **Retrying its own red PR:** the same single retry for a kogut PR whose failure the change did not cause, where a commit would fix nothing
- [x] **A guard on every call:** a hook that keeps secrets, tokens and other hosts out of the model's reach in every session, App tokens narrowed to each action, and every action in the portfolio's CI pinned to a commit
- [x] **One release, one merge:** a package family taken to one version across two Dependabot PRs holds both, so neither lands a mismatched pair
- [x] **Workflows that cannot start:** a workflow GitHub refuses to start, on any branch or event, is a finding of its own, and is never retried
- [x] **Docs that disagree with the code:** a Node version the docs state that the pin and `engines` do not, and a social preview older than its page, read as numbers and dates only
- [x] **Merged work that waits for a release:** changesets left a week with no version PR, and features and fixes left a week since the latest GitHub release, read as package names, bumps, commit types and dates only
- [x] **A read that fails is no answer:** a workflow whose file could not be read is neither retried nor started, and a Dependabot PR whose comments could not be read gets no command, so an outage never passes for a file or a PR that says no

</details>

## License

[MIT](LICENSE) © [Andrii Kohut](https://github.com/AKogut)
