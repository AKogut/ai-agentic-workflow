<p align="center">
  <img src=".github/assets/social-preview.png" alt="kogut, a repository maintenance agent: reviews Dependabot PRs, diagnoses red CI and audits hygiene across my portfolio" width="100%">
</p>

<h1 align="center">kogut</h1>

<p align="center">
  <b>An agentic maintainer for my portfolio repositories, built on Claude Code.</b><br>
  Code decides everything that needs no judgement, the model judges only what code can't, and I approve every write.
</p>

<p align="center">
  <a href="https://github.com/AKogut/ai-agentic-workflow/actions/workflows/ci.yml"><img src="https://github.com/AKogut/ai-agentic-workflow/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="./LICENSE"><img src="https://img.shields.io/badge/license-MIT-green.svg" alt="License: MIT"></a>
  <a href="https://docs.claude.com/en/docs/claude-code/overview"><img src="https://img.shields.io/badge/built_with-Claude_Code-D97757?logo=claude&logoColor=white" alt="Built with Claude Code"></a>
  <a href="./scripts"><img src="https://img.shields.io/badge/shell-bash_%2B_jq-4EAA25?logo=gnubash&logoColor=white" alt="Shell: bash + jq"></a>
  <a href="./.gitleaks.toml"><img src="https://img.shields.io/badge/secrets-gitleaks-blue.svg" alt="Secrets: gitleaks"></a>
</p>

<p align="center">
  <a href="#how-it-works">How it works</a> ·
  <a href="#agents-in-parallel">Agents in parallel</a> ·
  <a href="#security-model">Security model</a> ·
  <a href="#design-decisions">Design decisions</a> ·
  <a href="#quick-start">Quick start</a>
</p>

---

**kogut** keeps a portfolio of GitHub repositories up to date and green. It reviews Dependabot pull requests, including the breaking changes that hide behind green CI. It diagnoses failing workflows, keeps one issue per finding, opens fix PRs under its own GitHub identity, and posts a report for every repository to its own Discord channel.

## At a glance

- **Watches** 7 repositories, six portfolio projects and kogut itself, with 66 GitHub Actions workflows between them.
- **Acts** as its own GitHub App, `kogut-agent[bot]`, which is on no ruleset's bypass list, so its work and mine stay apart in the history.
- **Runs** in a local Claude Code session on my subscription: no server, no API key, no cloud runner.
- **Decides in code.** 38 bash and jq scripts hold every rule and every action, covered by 500+ policy checks in CI.
- **Asks first.** Every merge, PR, push, issue change and workflow run needs my approval, except one narrow tier of patches I chose to leave unattended.
- **Works as a team.** One main agent hands the reading to others in parallel: a doctor per red workflow, a reviewer per upgrade, a fixer per PR or task, and a reviewer for every change, as a planner in code decides.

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

1. **Collect.** [`collect.sh`](scripts/collect.sh) reads every watched repository with `gh` in about 25 seconds, without a model: open PRs and their checks, each workflow's run history, required checks from branch protection and rulesets, Dependabot alerts, the age of Actions secrets and the Node pin.
2. **Decide.** [`signals.jq`](scripts/signals.jq) reduces that state to signals, and the merge gate lives there. A Dependabot PR is ready only when every required check has passed, it is mergeable, it is not behind its base and it is past a three-day cooldown. A fix for a critical or high alert skips the cooldown, a repository without required checks never has a ready PR, and a PR whose versions cannot be read never is.
3. **Judge.** The model works only where judgement is needed. For a major bump it reads the release notes and searches the code for what changed. For a red workflow it reads the failed log and the code, classifies the cause as external, regression, dependency, infra or flaky, and proposes the smallest fix.
4. **Act.** Every write goes through a script that checks the rules again: [`merge-dependabot.sh`](scripts/merge-dependabot.sh) merges only what the gate calls ready, pinned to the commit it judged and never with `--admin`. [`run-workflow.sh`](scripts/run-workflow.sh) retries a red run, runs a stale one at the current head or turns a disabled workflow back on, and [`dependabot-command.sh`](scripts/dependabot-command.sh) unsticks a Dependabot PR where the rules say so. I approve each call.
5. **Remember.** [`issues.sh`](scripts/issues.sh) keeps one GitHub issue per finding, under a stable key from `signals.jq`. A run updates the issue's facts instead of opening a duplicate, and closes it once the finding is gone, so the issue list is kogut's memory between runs.
6. **Fix.** [`fix-start.sh`](scripts/fix-start.sh) opens a worktree at the default branch, and the model makes the smallest change there. [`fix-lockfile.sh`](scripts/fix-lockfile.sh) regenerates a lockfile in lockfile-only mode with scripts off, and [`open-fix-pr.sh`](scripts/open-fix-pr.sh) scans the change with gitleaks and opens it as `kogut-agent[bot]`. Follow-ups take the PR to green, and a conflict gets its base merged in. I merge.
7. **Report.** Each repository gets one block in the terminal and in its own Discord channel. A daily digest and a summary across all of them go out every morning, without the model.

The full specification, rule by rule, is in [CLAUDE.md](CLAUDE.md).

## Work it takes on

| Lane | Started by | What kogut does | Who merges |
|---|---|---|---|
| **Sweep** `/kogut` | me, on demand | merges what the gate calls ready, retries or re-enables workflows, keeps the issues, posts the reports | kogut, with my approval per call |
| **Fix** `/kogut fix` | me, naming the problem | the smallest change, as a PR from a worktree | me |
| **Task** `kogut-task` | my label on an issue | maintenance or a migration: a PR, or an answer on the issue | me |
| **Feature** `kogut-feature` | my label, then `kogut-plan-approved` | a plan first, code only after I approve it, as a draft PR that only CI runs | me |
| **Daily job** | launchd at 09:00 | the unattended patch tier, then the digest, with no model | the job, within that tier |

kogut also takes on two kinds of its own issues without a label: critical and high alerts that no open Dependabot PR fixes, and a major bump that needs a migration. I still approve and merge every PR.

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
    f["kogut-fixer<br/>follow-ups, tasks, features"] --> r["kogut-reviewer<br/>reads each diff"]
  end
  main["kogut, the main session<br/>merges, retries, dry runs,<br/>reports"]
  owner(["I approve each call"])
  plan --> wf --> agents --> main --> owner
```

| Agent | Takes on | Gives back | Can edit |
|---|---|---|---|
| [`kogut-ci-doctor`](.claude/agents/kogut-ci-doctor.md) | a red workflow on a default branch | the cause, the evidence, the smallest fix, whether a retry helps | no |
| [`kogut-upgrade-reviewer`](.claude/agents/kogut-upgrade-reviewer.md) | a major, majors split across PRs, or one update in several repositories | the breaking changes, and per PR `merge` or `owner` with what is affected | no |
| [`kogut-fixer`](.claude/agents/kogut-fixer.md) | a kogut PR that is red, has my review or conflicts; a task; a feature | a change in a worktree, a comment, an answer or a plan | its own worktree |
| [`kogut-reviewer`](.claude/agents/kogut-reviewer.md) | each change a fixer left | what would make me reject it | no |

- **The planner decides, in code.** [`agent-plan.jq`](scripts/agent-plan.jq) gives every red workflow a doctor and every major or shared update a reviewer. Fixers get at most one piece of work that writes per repository, because two writers would fight over a lockfile and a base, and `policy.parallel_agents` caps them per run. Held repositories wait.
- **A saved workflow starts the agents.** [`kogut-agents.js`](.claude/workflows/kogut-agents.js) takes the plan as its input, checks every entry again, and runs at most a few agents at once. Each review starts as soon as its fixer is done.
- **Agents prepare, they never act.** Every role runs with `permissionMode: dontAsk`, so a call that needs my approval is refused, not asked. Only the fixer edits, in its own worktree, and the reviewer reads the change itself through [`fix-diff.sh`](scripts/fix-diff.sh), not the fixer's account of it.
- **One session acts.** The main session shows me every title and diff together with the reviewer's findings, then runs the real calls, each one approved.
- **kogut cannot change its own agents.** A kogut PR that touches `.claude/settings.json`, `.claude/agents/` or `.claude/workflows/` is refused before anything leaves the machine.

## Security model

kogut reads text written by strangers. Dependabot copies upstream release notes into its PRs verbatim, and CI logs can contain anything. The design assumes that text is hostile.

- **Least privilege.** [`.claude/settings.json`](.claude/settings.json) allows only read-only commands and the kogut scripts. Repository edits, workflow changes and `gh pr merge --admin` are denied. Merges, fix PRs, issue changes, `git push`, a `gh api` call that writes and a `curl` that sends data all need my approval.
- **Its own identity.** kogut acts as a GitHub App that can write code, PRs, issues and workflow files in the repositories it watches, and nothing else. It is on no bypass list, so it cannot merge past a red check, and a script that writes refuses to run without the App's token rather than fall back to mine. Reads can use a read-only token of the App too, as an opt-in.
- **Policy in code.** The model can hold a PR back but cannot merge past a blocker. The rules are covered by [tests](tests/run.sh).
- **Secrets stay local.** Discord webhooks live in a gitignored `.env` that the model is denied from reading, and the App's private key lives outside the repository with mode 600. [`notify.sh`](scripts/notify.sh) never prints a URL, and mentions are off, so quoted text cannot ping anyone.
- **Updates never run locally.** Dependabot branches run only in GitHub's CI. A lockfile is regenerated in lockfile-only mode: no `node_modules`, no lifecycle scripts, no pnpmfile hooks.
- **`main` is protected.** Pull requests only, squash merges, and CI must pass first: lint, policy tests and a gitleaks scan of the full history. Every portfolio repository uses the same ruleset.

The full threat table is in [SECURITY.md](SECURITY.md).

## Discord reports

Each repository gets a report on every run, even when nothing needs doing. A quiet channel then means kogut did not run, not that all is well. An excerpt from a real run:

> **🟡 ai-flaky-test-triage**<br>
> **kogut would merge:** [#210](https://github.com/AKogut/ai-flaky-test-triage/pull/210) (vite 8.3.4 → 8.3.5, patch, checks green)<br>
> **CI:** main is green. Isolated failures in the last 30 runs: CI 1/30, Dependabot Updates 1/30. That is below the threshold, so kogut did not investigate them.<br>
> …

## Design decisions

| Decision | Why |
|---|---|
| Runs locally in Claude Code, on demand | It runs on my Claude subscription and needs no API key or server. Approvals stay interactive. |
| Approvals are permission prompts | A sentence in a prompt can be argued with. An `ask` rule in the harness cannot. |
| A GitHub App instead of my token | The history shows what the agent did and what I did. The App holds only the permissions kogut needs and cannot bypass a ruleset. |
| Agents prepare in parallel, one session acts | Several tasks at once save my time, but an agent that acts on its own would spend my approval. The planner and a saved workflow decide in code what runs at once, agents run with `dontAsk`, a reviewer reads each diff, and I approve every call from one place. |
| Unattended merges for one narrow tier | Five `@types/node` patches should not wait for me to come back at a given hour. A launchd job with no model merges patches to direct dev dependencies past the cooldown, when the title and Dependabot's own commit metadata both say so and the default branch is green. I gave up reviewing those, knowingly: a bad patch that outlasts the cooldown and passes CI lands without anyone looking. |
| Features need a plan I approved | A feature takes judgement, so it goes through its own lane: a plan on the issue, code only after my label, and a draft PR that CI alone has run. It stays small enough to review, and I merge it. |
| A stop switch in code, not in a note | When I work in a repository, kogut stays out. `hold.sh` makes every writing script refuse it, and a damaged switch holds everything rather than nothing. |
| Logs are read for a name, never carried | A log is untrusted text, so `run-cause.sh` reduces it to a signature's name from a table of real failures, and nothing else reaches the snapshot, a report or an issue. A forged signature can cost one retry at most. |
| Every failed job is read, within a fixed cost | A run is explained only when each of its failed jobs is. `run-cause.sh` reads the annotations of every failed job, then logs up to 6 MB a run, and never takes one job's text as the cause of another's. |
| A conflict is settled by a merge, not a second PR | A commit on top of a branch cannot settle a conflict with its base. kogut merges the base into the branch as one commit the branch fast-forwards to, regenerates the lockfile, and I approve what the PR holds against the base. |
| kogut watches itself, but never its permissions | A fix PR here can change kogut's scripts and skill, which I review like any fix. No kogut PR may change a `.claude/settings.json`, an agent or a workflow, here or anywhere: what an agent may run, which tools it has and how many start are mine to set, by hand. |
| Secrets go by age, and only by age | GitHub gives a secret's name and date, never its value or expiry. kogut warns at 80 days, says the secret may have expired, and leaves rotating it to me. |
| A daily digest without the model | kogut only works when it is started, so a draft whose hold date had passed once sat unnoticed for six days. A launchd job now posts each repository's state every morning with `jq`, spending no tokens and changing nothing on GitHub. |
| Reading as the App is an opt-in | My login carries the admin bypass, and over SSH `gh` cannot reach the keychain. A read-only token of the App has neither problem but reads only what I granted, so a section it cannot read says so instead of reading it another way. |
| Fix commits built through the API | No git credentials on disk. The script checks that GitHub's tree hashes to the staged one, so the PR holds exactly the diff that was shown. |
| Bash, `gh` and `jq`, no runtime dependencies | The work is API calls and JSON. The scripts stay compatible with the bash 3.2 that ships with macOS. |
| Code is read from `origin`, never the working copy | A working copy may be on any branch with any local edits. |

## Quick start

```sh
git clone https://github.com/AKogut/ai-agentic-workflow.git && cd ai-agentic-workflow
cp .env.example .env              # one Discord webhook per repository, and one for the summary if wanted
./scripts/notify.sh --check       # checks every webhook without posting
./scripts/app.sh manifest         # registers the GitHub App kogut acts as
./scripts/app.sh check            # once it is installed: a token for every repository
claude                            # then run /kogut analyze
```

Requires [Claude Code](https://docs.claude.com/en/docs/claude-code/overview), an authenticated [`gh`](https://cli.github.com/), `jq`, `curl`, `openssl` and [`gitleaks`](https://github.com/gitleaks/gitleaks), plus `npm` and the `pnpm` version a repository's `packageManager` names, for lockfile fixes. The watched repositories, their local clones and the policy numbers are in [`kogut.config.json`](kogut.config.json). An App registered by hand is stored with `./scripts/app.sh import <id>`.

| Command | What it does |
|---|---|
| `/kogut` | Hands the reading to its agents, merges what is ready, follows up its own PRs, takes on the issues I labelled, updates the kogut issues, posts to Discord and prints the report |
| `/kogut flakemetry` | Does the same for one repository |
| `/kogut analyze` | Prints the report in the terminal only |
| `/kogut fix flakemetry <what>` | Opens one fix as a pull request from `kogut-agent[bot]` |
| `/kogut tasks` | Takes on the issues I labelled `kogut-task` or `kogut-feature`, several repositories at once |
| `/kogut progress` | Reports what kogut did in the last 7 days next to what I did (`--days N` or `--since YYYY-MM-DD` for another window) |

To run it from any directory:

```sh
kogut() { (cd ~/GitHub/ai-agentic-workflow && claude "/kogut $*"); }
```

## Repository layout

```
.claude/
  skills/kogut/SKILL.md       the procedure /kogut follows: the judgement half
  agents/                     ci-doctor, upgrade-reviewer, fixer and reviewer, run in parallel
  workflows/kogut-agents.js   runs the planned agents, a few at once, a reviewer per change
  settings.json               what the model may run, must ask for, never runs
scripts/                      the deterministic half: collection, policy and every action
tests/run.sh                  policy tests against fixed snapshots, with the clock pinned
kogut.config.json             watched repositories, policy numbers, and whom kogut reads as
```

| Area | Scripts |
|---|---|
| Collect and decide | [`collect.sh`](scripts/collect.sh), [`signals.jq`](scripts/signals.jq), [`releases.sh`](scripts/releases.sh), [`run-cause.sh`](scripts/run-cause.sh), [`causes.jq`](scripts/causes.jq) |
| Act on GitHub | [`merge-dependabot.sh`](scripts/merge-dependabot.sh), [`auto-merge.sh`](scripts/auto-merge.sh), [`run-workflow.sh`](scripts/run-workflow.sh), [`dependabot-command.sh`](scripts/dependabot-command.sh), [`dismiss-alert.sh`](scripts/dismiss-alert.sh), [`dismiss.jq`](scripts/dismiss.jq), [`prune-branches.sh`](scripts/prune-branches.sh) |
| Issues, tasks and features | [`issues.sh`](scripts/issues.sh), [`issues.jq`](scripts/issues.jq), [`agent-plan.sh`](scripts/agent-plan.sh), [`agent-plan.jq`](scripts/agent-plan.jq), [`task-reply.sh`](scripts/task-reply.sh), [`feature.jq`](scripts/feature.jq), [`feature-state.jq`](scripts/feature-state.jq) |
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

## Milestones

<details>
<summary>Everything shipped so far, from a read-only report to agents in parallel</summary>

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

</details>

## License

[MIT](LICENSE) © Andrii Kohut
