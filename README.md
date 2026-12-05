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
  <a href="./tests/run.sh"><img src="https://img.shields.io/badge/policy_checks-500%2B-brightgreen.svg" alt="Policy checks: 500+"></a>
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
  <a href="#getting-started">Getting started</a>
</p>

---

**kogut** keeps the seven repositories of my test-automation portfolio up to date and green, its own included. It reviews Dependabot pull requests, including the breaking changes that hide behind green CI. It works out why a workflow is red, keeps one issue per finding, opens fix PRs under its own GitHub App identity and posts a report for every repository to its own Discord channel. It has maintained my portfolio since 30 October 2026.

## Results

What kogut did in its first five weeks, from 30 Oct to 4 Dec 2026, as counted by `/kogut progress`:

| **77** | **29** | **24** | **66** | **500+** |
|:---:|:---:|:---:|:---:|:---:|
| Dependabot PRs merged | fix PRs opened, 28 merged after my review | issues filed, 18 closed once the finding was gone | workflows watched across 7 repositories | policy checks on every PR |

## Highlights

- **Deterministic core, model at the edges.** 38 bash and jq scripts collect state, apply the merge gate and carry out every action. The model is called in only for what needs judgement: release notes read against the code, and the cause of a red workflow.
- **Guardrails the model cannot argue with.** Approvals are permission rules in the harness (`allow`, `ask`, `deny`), not sentences in a prompt. The merge policy is tested code, so a persuasive PR body cannot talk the agent past a blocker.
- **Its own identity, with least privilege.** kogut writes as the GitHub App `kogut-agent[bot]`, which is on no ruleset's bypass list. Every token it writes with lasts an hour and covers one repository, and its history stays apart from mine.
- **Built for hostile input.** Release notes, PR bodies and CI logs are treated as untrusted. A log is reduced to the name of a known failure before anything is stored, and Discord posts go out with mentions off.
- **A team of agents, planned in code.** One main agent hands the reading to others in parallel: a doctor per red workflow, a reviewer per upgrade, a fixer per PR or task, and a reviewer for every change. A planner in code decides who gets what, and only the main session acts, with my approval.
- **Tested like production code.** Policy checks run with the clock pinned, alongside ShellCheck, a gitleaks scan of the full history and required checks on a protected `main`.
- **No infrastructure.** No server, no API key and no cloud runner. It runs in a local Claude Code session on my subscription, and the daily job runs on launchd without the model.

## Why

Six portfolio repositories, 64 workflows and a weekly stream of Dependabot PRs are more upkeep than one person keeps up with by hand. The costly failures are the quiet ones:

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

1. **Collect.** [`collect.sh`](scripts/collect.sh) reads every watched repository with `gh` in about 25 seconds, without a model: open PRs and their checks, each workflow's run history, required checks, Dependabot alerts, the age of Actions secrets and the Node pin.
2. **Decide.** [`signals.jq`](scripts/signals.jq) reduces that state to signals, and the merge gate lives there. A Dependabot PR is ready only when every required check has passed, it is mergeable, it is not behind its base and it is past a three-day cooldown. A fix for a critical or high alert skips the cooldown.
3. **Judge.** The model works only where judgement is needed. For a major bump it reads the release notes and searches the code for what changed. For a red workflow it reads the failure, classifies the cause as external, regression, dependency, infra or flaky, and proposes the smallest fix. Agents do this reading in parallel, one per red workflow and one per upgrade.
4. **Act.** Every write goes through a script that checks the rules again. [`merge-dependabot.sh`](scripts/merge-dependabot.sh) merges only what the gate calls ready, pinned to the commit it judged and never with `--admin`. [`run-workflow.sh`](scripts/run-workflow.sh) retries, restarts or re-enables a workflow where the rules say so. I approve each call.
5. **Remember.** [`issues.sh`](scripts/issues.sh) keeps one GitHub issue per finding, under a stable key. A run updates the issue instead of opening a duplicate, and closes it once the finding is gone, so the issue list is kogut's memory between runs.
6. **Fix.** [`fix-start.sh`](scripts/fix-start.sh) opens a worktree, the model makes the smallest change there, and [`open-fix-pr.sh`](scripts/open-fix-pr.sh) scans it with gitleaks and opens it as `kogut-agent[bot]`. Follow-ups take the PR to green, and a conflict gets its base merged in. I merge.
7. **Report.** Each repository gets one block in the terminal and in its own Discord channel. A daily digest and a summary across all of them go out every morning, without the model.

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
| **Feature** `kogut-feature` | my label, then `kogut-plan-approved` | a plan first, code only after I approve it, as a draft PR that only CI runs | me |
| **Ideas** `/kogut ideas` | me, on demand | a scout per repository in the feature lane proposes a few ideas as `kogut-idea` issues | nothing to merge: my `kogut-feature` label sends one to the feature lane |
| **Daily job** | launchd at 09:00 | the unattended patch tier, then the digest, with no model | the job, within that tier |

kogut also takes on two kinds of its own issues without a label: critical and high alerts that no open Dependabot PR fixes, and a major bump that needs a migration. I still merge every PR kogut opens.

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
- **A saved workflow starts the agents.** [`kogut-agents.js`](.claude/workflows/kogut-agents.js) takes the plan as its input, checks every entry again, and runs at most a few agents at once. Each review starts as soon as its fixer is done.
- **Agents prepare, they never act.** Every role runs with `permissionMode: dontAsk`, so a call an `ask` rule covers is refused, not asked, and in auto mode, where the session's mode overrides theirs, my permission hook denies them instead. Only the fixer edits, in its own worktree, and the reviewer reads the change itself through [`fix-diff.sh`](scripts/fix-diff.sh), not the fixer's account of it.
- **One session acts.** The main session reads every diff with the reviewer's findings, runs the real calls and reports them. Nothing waits for me.
- **kogut cannot change its own agents.** A kogut PR that touches `.claude/settings.json`, `.claude/agents/` or `.claude/workflows/` is refused before anything leaves the machine.

## Security model

kogut reads text written by strangers. Dependabot copies upstream release notes into its PRs verbatim, and CI logs can contain anything. The design assumes that text is hostile.

- **Least privilege.** [`.claude/settings.json`](.claude/settings.json) allows only read-only commands and the kogut scripts. Merges, PRs, issue changes, `git push`, a `gh api` call that writes and a `curl` that sends data are `ask` rules: my permission hook approves them for the main session, denies them to kogut's agents, and refuses a short critical list outright (a force-push, a deleted repository, secrets, `--admin`, a lifted hold). Repository edits and `gh pr merge --admin` are denied.
- **Its own identity.** The GitHub App can write code, PRs, issues and workflow files in the repositories it watches, and nothing else. A script that writes refuses to run without the App's token rather than fall back to mine. Reads can use a read-only App token too, as an opt-in.
- **Policy in code.** The model can hold a PR back but cannot merge past a blocker, and the rules are covered by [tests](tests/run.sh).
- **Secrets stay local.** Discord webhooks live in a gitignored `.env` the model may not read, and the App's private key lives outside the repository with mode 600. [`notify.sh`](scripts/notify.sh) never prints a URL.
- **Updates never run locally.** Dependabot branches run only in GitHub's CI. A lockfile is regenerated in lockfile-only mode: no `node_modules`, no lifecycle scripts, no pnpmfile hooks.
- **A stop switch.** [`hold.sh`](scripts/hold.sh) makes every script that writes refuse a repository, and a switch that cannot be read holds them all.
- **`main` is protected.** Pull requests only, squash merges, and CI must pass first: lint, policy tests and a gitleaks scan of the full history. Every portfolio repository uses the same ruleset.

The full threat table is in [SECURITY.md](SECURITY.md).

## Design decisions

| Decision | Why |
|---|---|
| Runs locally in Claude Code, on demand | It runs on my Claude subscription and needs no API key or server. A permission hook answers every prompt, so a run finishes without me. |
| Approvals are permission prompts | A sentence in a prompt can be argued with. An `ask` rule in the harness cannot. |
| A GitHub App instead of my token | The history shows what the agent did and what I did. The App holds only the permissions kogut needs and cannot bypass a ruleset. |
| Agents prepare in parallel, one session acts | An agent that acts on its own would spend my approval. Code decides what runs at once, a reviewer reads each diff, and one session acts. |
| Unattended merges for one narrow tier | Patches to direct dev dependencies past the cooldown merge without me, from a launchd job with no model. I gave up reviewing those knowingly: a bad patch that outlasts the cooldown and passes CI lands without anyone looking. |
| Logs are read for a name, never carried | A log is untrusted text, so it is reduced to a signature's name from a table of real failures, and nothing else reaches a report or an issue. |

The full list, grouped by theme, is in [docs/design-decisions.md](docs/design-decisions.md).

## Tech stack

| Layer | Tools |
|---|---|
| Agent runtime | Claude Code: a skill for the procedure, two subagent roles, a saved workflow and permission rules |
| Logic and actions | bash 3.2, `jq`, `gh` (REST and GraphQL), `curl`, `openssl` for the App's JWT |
| GitHub | a GitHub App with installation tokens narrowed per action, rulesets, Dependabot |
| Scheduling | launchd, for the daily job only |
| Reporting | Discord webhooks: one channel per repository and one for the summary |
| Quality | a policy test runner with a pinned clock, ShellCheck, gitleaks and GitHub Actions |

## Getting started

Requires [Claude Code](https://docs.claude.com/en/docs/claude-code/overview), an authenticated [`gh`](https://cli.github.com/), `jq`, `curl`, `openssl` and [`gitleaks`](https://github.com/gitleaks/gitleaks), plus `npm` and the `pnpm` version a repository's `packageManager` names, for lockfile fixes.

```sh
git clone https://github.com/AKogut/ai-agentic-workflow.git && cd ai-agentic-workflow
cp .env.example .env              # one Discord webhook per repository, and one for the summary if wanted
./scripts/notify.sh --check       # checks every webhook without posting
./scripts/app.sh manifest         # registers the GitHub App kogut acts as
./scripts/app.sh check            # once it is installed: a token for every repository
claude                            # then run /kogut analyze
```

The watched repositories, their local clones and the policy numbers are in [`kogut.config.json`](kogut.config.json). An App registered by hand is stored with `./scripts/app.sh import <id>`.

| Command | What it does |
|---|---|
| `/kogut` | Hands the reading to its agents, merges what is ready, follows up its own PRs, takes on the issues I labelled, updates the kogut issues, posts to Discord and prints the report |
| `/kogut flakemetry` | Does the same for one repository |
| `/kogut analyze` | Prints the report in the terminal only |
| `/kogut fix flakemetry <what>` | Opens one fix as a pull request from `kogut-agent[bot]` |
| `/kogut tasks` | Takes on the issues I labelled `kogut-task` or `kogut-feature`, several repositories at once |
| `/kogut ideas` | Proposes ideas for the repositories in the feature lane, as issues I can label `kogut-feature` |
| `/kogut progress` | Reports what kogut did in the last 7 days next to what I did (`--days N` or `--since YYYY-MM-DD` for another window) |

To run it from any directory:

```sh
kogut() { (cd ~/GitHub/ai-agentic-workflow && claude "/kogut $*"); }
```

## Project structure

```
.claude/
  skills/kogut/SKILL.md       the procedure /kogut follows: the judgement half
  agents/                     ci-doctor, upgrade-reviewer, scout, fixer and reviewer, run in parallel
  workflows/kogut-agents.js   runs the planned agents, a few at once, a reviewer per change
  settings.json               what the model may run, must ask for, never runs
scripts/                      the deterministic half: collection, policy and every action
tests/run.sh                  policy tests against fixed snapshots, with the clock pinned
docs/                         design decisions
kogut.config.json             watched repositories, policy numbers, and whom kogut reads as
```

| Area | Scripts |
|---|---|
| Collect and decide | [`collect.sh`](scripts/collect.sh), [`signals.jq`](scripts/signals.jq), [`releases.sh`](scripts/releases.sh), [`run-cause.sh`](scripts/run-cause.sh), [`causes.jq`](scripts/causes.jq) |
| Act on GitHub | [`merge-dependabot.sh`](scripts/merge-dependabot.sh), [`auto-merge.sh`](scripts/auto-merge.sh), [`run-workflow.sh`](scripts/run-workflow.sh), [`dependabot-command.sh`](scripts/dependabot-command.sh), [`dismiss-alert.sh`](scripts/dismiss-alert.sh), [`dismiss.jq`](scripts/dismiss.jq), [`prune-branches.sh`](scripts/prune-branches.sh) |
| Issues, tasks and features | [`issues.sh`](scripts/issues.sh), [`issues.jq`](scripts/issues.jq), [`agent-plan.sh`](scripts/agent-plan.sh), [`agent-plan.jq`](scripts/agent-plan.jq), [`task-reply.sh`](scripts/task-reply.sh), [`feature.jq`](scripts/feature.jq), [`feature-state.jq`](scripts/feature-state.jq), [`ideas.jq`](scripts/ideas.jq), [`propose-ideas.sh`](scripts/propose-ideas.sh) |
| Fixes | [`fix-start.sh`](scripts/fix-start.sh), [`fix-lockfile.sh`](scripts/fix-lockfile.sh), [`fix-diff.sh`](scripts/fix-diff.sh), [`open-fix-pr.sh`](scripts/open-fix-pr.sh), [`update-fix-pr.sh`](scripts/update-fix-pr.sh), [`pr-feedback.sh`](scripts/pr-feedback.sh) |
| Reports | [`notify.sh`](scripts/notify.sh), [`digest.sh`](scripts/digest.sh), [`digest.jq`](scripts/digest.jq), [`summary.jq`](scripts/summary.jq), [`progress.sh`](scripts/progress.sh), [`progress.jq`](scripts/progress.jq) |
| Operations | [`daily.sh`](scripts/daily.sh), [`digest-schedule.sh`](scripts/digest-schedule.sh), [`hold.sh`](scripts/hold.sh), [`app.sh`](scripts/app.sh), [`lib.sh`](scripts/lib.sh), [`repo.sh`](scripts/repo.sh), [`failed-log.sh`](scripts/failed-log.sh) |

## Development

```sh
git config core.hooksPath .githooks   # gitleaks scans every commit
./tests/run.sh                        # 500+ policy checks
shellcheck scripts/*.sh tests/*.sh
```

See [CONTRIBUTING.md](CONTRIBUTING.md) for the ground rules.

## Documentation

| Document | What is in it |
|---|---|
| [CLAUDE.md](CLAUDE.md) | The full specification, rule by rule, and the history of every capability |
| [SKILL.md](.claude/skills/kogut/SKILL.md) | The procedure the model follows when `/kogut` runs |
| [SECURITY.md](SECURITY.md) | The threat table: each risk and the control that answers it |
| [docs/design-decisions.md](docs/design-decisions.md) | Every design decision and the reason for it |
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

## Milestones

<details>
<summary>Everything shipped so far, from a read-only report to a team of agents</summary>

- [x] **Analysis:** `/kogut analyze`, a read-only report
- [x] **Discord:** a channel per repository
- [x] **Hygiene baseline:** required checks, auto-merge, Dependabot config and alerts in every watched repository
- [x] **Merging:** Dependabot PRs merged through a script that re-checks the policy itself
- [x] **Fixes:** prepared in a worktree and opened as a PR by `kogut-agent[bot]` after I approve
- [x] **Identity:** a GitHub App, so the agent's work and mine stay apart in the history
- [x] **Issues:** one issue per finding, updated every run and closed once the finding is gone
- [x] **Follow-up:** kogut takes its own PRs to green and answers review comments
- [x] **Tasks:** issues I label `kogut-task` become PRs, within maintenance and migrations
- [x] **Parallel work:** several tasks at once, one writer per repository, and I approve the PRs together
- [x] **Features:** an issue I label gets a plan first, code only after I approve it, CI as the only runner, and I merge
- [x] **Lockfile fixes:** `overrides` for transitive alerts that Dependabot cannot fix, with the lockfile regenerated in lockfile-only mode
- [x] **Security fixes first:** a Dependabot PR that fixes a critical or high alert skips the cooldown
- [x] **Dependabot commands:** stuck Dependabot PRs get `@dependabot rebase` or `recreate`, under my login, because Dependabot refuses an App
- [x] **Progress:** `/kogut progress`, what kogut did over a window next to what I did
- [x] **Workflow runs:** a retry, a run at the current head, a workflow turned back on, or a run on a PR's branch, by `kogut-agent[bot]`
- [x] **Daily digest:** each repository's state in its channel every morning, without the model
- [x] **Node runtime:** each repository's Node pin checked against Node's release schedule and its own `engines`
- [x] **Alert dismissals:** one package's alerts dismissed with a recorded reason, only when I ask, and never a critical one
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
- [x] **Agents in parallel:** a fixer per task and a reviewer per change, started by a saved workflow, preparing only, with every write approved from one session
- [x] **One agent, a team behind it:** the sweep hands red workflows to doctors, upgrades to reviewers, and follow-ups and labelled tasks to fixers, all planned in code
- [x] **Unattended:** a permission hook answers every prompt, refuses the critical ones and kogut's own agents, so a run finishes without me
- [x] **Ideas:** a scout per repository proposes ideas as issues, and only my label sends one to the feature lane

</details>

## License

[MIT](LICENSE) © [Andrii Kohut](https://github.com/AKogut)
