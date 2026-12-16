# History

Why kogut's rules are what they are: what the owner decided, and what went wrong before a rule existed. The rules themselves are in [CLAUDE.md](../CLAUDE.md), which refers to these items by number, and how each one works is in the code. Where the two disagree, CLAUDE.md is right.

The date is the day the item reached `main`. Until 2026-12-16 each item also told how it was built: [the full text](https://github.com/AKogut/ai-agentic-workflow/blob/e082e78fbf6476fe72852f4687e8fb83de1317d9/docs/history.md) is in git. Items 1, 2, 3, 5, 18, 24, 26 and 28 are left out: no rule refers to them, and what still matters in them is in CLAUDE.md or in [design-decisions.md](design-decisions.md).

| Item | Since | What was decided, and why |
|---|---|---|
| 4 | 2026-10-30 | Dependabot PRs merge only through a script that judges each one. On 2026-11-03 the owner agreed that one call may name several PRs of one repository. A major stays a call of its own. |
| 6 | 2026-10-30 | Issues are kogut's memory: one per finding, closed once the finding is gone. |
| 7 | 2026-10-30 | kogut answers the owner's review on its own PRs, and nobody else's counts. After `policy.followup_limit` follow-ups the PR is the owner's. |
| 8 | 2026-10-30 | The owner set a task's scope to maintenance and migrations, and agreed that kogut takes on its alerts issue and its issues for majors without a label. |
| 9 | 2026-10-30 | The owner approved installs that write only the lockfile. `pnpm update` is out because it installs `node_modules` even with `--lockfile-only`. |
| 10 | 2026-11-01 | A fix for a high alert should not sit out the cooldown, so it skips that one blocker and no other. A group across several directories names none, so nothing says which alert it fixes. |
| 11 | 2026-11-01 | Commands to Dependabot go out under the owner's login, which the owner agreed to on 2026-11-03: Dependabot refuses the App, since it takes commands only from users with push access. |
| 12 | 2026-11-01 | Code counts every figure in the progress report. The model adds links, never figures. |
| 13 | 2026-11-01 | kogut may retry, start or enable a workflow, with a token that can do only that. A run on a PR's branch has the repository's secrets, hence the cooldown, `--workflows` and the cap per head. |
| 14 | 2026-11-03 | The digest uses no model, so it spends nothing from the subscription, and it writes nothing on GitHub. For it the owner reversed an earlier "no cron", until item 48. |
| 15 | 2026-11-03 | The Node watch flags a pin past its end of life or outside `engines`. Without Node's schedule or one of the files it flags nothing and closes nothing. |
| 16 | 2026-11-03 | A dismissal is the owner's word: a sweep only proposes one, and the reason stays on record on GitHub, where the alert can be reopened. A critical alert is never dismissed. |
| 17 | 2026-11-03 | kogut deletes merged branches only when the owner asks, and only one whose tip is exactly the head of a merged PR. Every other branch is kept, with the reason. |
| 19 | 2026-11-03 | The owner gave up approving one narrow tier, and accepted that a hostile or broken patch that outlasts the cooldown and passes CI lands unseen. On 2026-11-09 the owner capped it at one PR per repository a day, so the default branch has its CI result before the next. |
| 20 | 2026-11-03 | GitHub returns neither a secret's value nor its expiry, only its name and date, so kogut can say no more than that it may have expired. |
| 21 | 2026-11-03 | A run is only as explained as its least explained job: a kind outage failed five jobs, and reading three left it unknown. Log text is untrusted, so only a signature's name is kept. On 2026-11-24 a retried Pages deploy uploaded a second artifact, which `actions/deploy-pages` refuses, so such a workflow is started afresh. A deploy through a reusable workflow or a composite action is not seen. |
| 22 | 2026-11-03 | Background agents only prepare and the main session acts. One writer per repository keeps two fixes from meeting in the same files. |
| 23 | 2026-11-03 | The owner allowed features, with a plan approved first, CI as the only runner and every merge the owner's. On 2026-12-05 the lane grew from `mobile-task-manager-automation` to five repositories. `ephemeral-k8s-test-envs` is in maintenance, and this repository is out so that kogut builds nothing into its own policy code. |
| 25 | 2026-11-13 | The daily summary gathers in one place what waits for the owner. It judges nothing, and a summary that fails costs no repository its report. |
| 27 | 2026-11-13 | A kogut PR that locked young releases waited only because its text said so. Now code dates them and holds the PR. |
| 29 | 2026-11-13 | A commit on top of a PR cannot settle a conflict with its base, so flakemetry #464 had to be opened again as #466. The base is merged in instead. |
| 30 | 2026-12-04 | Agents got roles, and a reviewer reads the change itself, not the fixer's account of it. |
| 31 | 2026-12-04 | `/kogut` is the one session that starts agents, from a plan made by code. What an agent returns is a claim, so the main session checks the evidence first. |
| 32 | 2026-12-04 | One session switched the shared checkout's branch under another and mixed their uncommitted edits. Each session now has its own worktree, and all of them share one `.kogut/`. |
| 33 | 2026-12-05 | The owner decided that sessions work to the end alone, so a hook on the owner's machines answers the permission prompts. It refuses a short critical list, and it denies kogut's own agents everything that asks, because in auto mode the session's mode overrides their `dontAsk`. |
| 34 | 2026-12-05 | The owner let kogut propose ideas on 2026-12-04, and only where features go, since an idea that cannot become a feature is noise. |
| 35 | 2026-12-06 | restful-booker #201 went red because the platform it tests answered 403 for two minutes. One retry per head covers that. GitHub runs it with no Actions secrets, so the cooldown holds the merge and not the retry. |
| 36 | 2026-12-06 | ai-flaky #309 went red on a test the change did not touch, and a follow-up would have spent an attempt to fix nothing. kogut's own PRs get the same single retry. |
| 37 | 2026-12-06 | Dependabot failed six times in flakemetry because another package held `glob` back and an override held `minimatch`. No retry helps there, only a fix, and it is not the repository's CI that is red. |
| 38 | 2026-12-07 | Hardening: the guard hook, no `curl` without asking, tokens narrowed to each call, and every action pinned to a commit SHA. |
| 39 | 2026-12-08 | Six of ten upgrade reviewers judged again what the day before had judged, and the ten spent some 750k tokens. A verdict is kept for a week and no longer, because it judged the code as it was that day. |
| 40 | 2026-12-08 | One Vitest release came split across flakemetry #588 and #590. Either alone would have locked a pair that does not match, and only a reviewer's reading noticed. |
| 41 | 2026-12-08 | GitHub refused every `pull_request_target` run in ephemeral-k8s-test-envs for three days, and kogut saw nothing, because a refused run has no job and no log. A retry is refused the same way. |
| 42 | 2026-12-08 | Two repositories' docs still named an old Node next to a `.nvmrc` of 26, and two social previews showed old test counts. Documents are untrusted text, so only their Node majors are kept. |
| 43 | 2026-12-08 | A failed read piped into `grep -q` said a workflow "cannot be started by hand" when it could. Inputs reach `run:` steps and `runs-on`, so a value of kogut's choosing would be a way in: only a listed choice goes through. |
| 44 | 2026-12-08 | A fix merged in flakemetry sat unreleased with nothing to say so. A week lets a burst of work go out together without a fix waiting a month. The owner excluded `ephemeral-k8s-test-envs` (maintenance) and `restful-booker-api-testing` (a test suite nobody installs), where nothing waits for a release. |
| 45 | 2026-12-08 | An unread workflow file left every flag false, and false is the side that acts: it could offer a retry of a Pages deploy. A failed read of a PR's comments could have posted the same command to Dependabot twice. |
| 46 | 2026-12-08 | The rule against retrying a Pages deploy stood only on the default branch. A PR's own run uses its own file, so that file is read too before a retry. |
| 47 | 2026-12-08 | kogut's PRs past the tenth came back without reviews or commits, so the owner's feedback never showed and the follow-up limit did not hold. Each PR is now read on its own, and one that cannot be read waits. |
| 48 | 2026-12-09 | The owner found the daily job in Login Items as "bash" from an unknown developer, switched it off, and decided that kogut does nothing on its own. Putting it back on launchd is the owner's decision. |
| 49 | 2026-12-09 | A new digest of the same image tag names no version, so only the owner could merge it, every time. A SHA of an action or a submodule can be any code, so that one stays blocked. The same day the owner had the auto-merge workflows of two repositories removed, so that nothing merged without them; since 2026-12-16 flakemetry merges its own routine updates. |
| 50 | 2026-12-10 | The npm on PATH rewrote 132 lines of a lockfile instead of 5 and locked a vulnerable `minimatch` again, because the repository pins a newer Node. Installing one reaches a host other than GitHub, so it is the owner's. |
| 51 | 2026-12-14 | Nine medium alerts opened in flakemetry that Dependabot could not fix, and nothing took them on. The owner decided that kogut does, once Dependabot says it cannot. |
| 52 | 2026-12-14 | The same for an update that names several packages. The owner asked that a sweep propose dismissing a low alert Dependabot cannot update. It only proposes. |
| 53 | 2026-12-14 | Dependabot's word on a package was sometimes weeks old and would have matched an alert raised since. It counts only from a run made after the alert. |
| 54 | 2026-12-16 | A review found places where a script took a failed read, an older commit or a name for an answer; history shows no wrong merge. Dependabot moves an open PR to a newer release in place, so the cooldown counts from the release and not from the PR. flakemetry's head read as green from the commit before it, so the unattended tier waits for CI on the head itself. |
| 55 | 2026-12-16 | The hook that checks every call was not on the list of files only the owner changes, and neither was a link in the place of `.claude`, which git shows as one path. macOS also opens some names with a look-alike letter as the same file. |
| 56 | 2026-12-16 | A skill's frontmatter can let tools run without asking and set hooks, so a fix to a skill was one more way for kogut to propose its own permissions. The owner decided that those lines are the owner's, and the rest of a skill still goes to review like any fix. |
