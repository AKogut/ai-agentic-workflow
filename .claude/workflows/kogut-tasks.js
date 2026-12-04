export const meta = {
  name: 'kogut-tasks',
  description: 'Prepare the work task-plan.sh put in run, one kogut-fixer per entry, and review each change with kogut-reviewer',
  whenToUse: 'From /kogut tasks only, when ./scripts/task-plan.sh puts more than one entry in run; args is that run array as printed',
  phases: [
    { title: 'Prepare', detail: 'one kogut-fixer per entry of run' },
    { title: 'Review', detail: 'one kogut-reviewer per change left in a worktree' },
  ],
}

const SLUG = /^[a-z0-9][a-z0-9-]{1,48}$/
const REPO = /^[A-Za-z0-9._-]+$/

const PREPARED = {
  type: 'object',
  properties: {
    outcome: { type: 'string', enum: ['fix', 'build', 'answer', 'plan', 'stopped'] },
    slug: { type: 'string' },
    text: { type: 'string' },
    lockfile: { type: 'string' },
    summary: { type: 'string' },
  },
  required: ['outcome', 'slug', 'text', 'lockfile', 'summary'],
}

const VERDICT = {
  type: 'object',
  properties: {
    ok: { type: 'boolean' },
    problems: { type: 'array', items: { type: 'string' } },
  },
  required: ['ok', 'problems'],
}

const valid = w =>
  w !== null && typeof w === 'object' &&
  typeof w.repo === 'string' && REPO.test(w.repo) &&
  Number.isInteger(w.number) && w.number > 0 &&
  ((w.lane === 'task' && w.needs === 'start') || (w.lane === 'feature' && (w.needs === 'plan' || w.needs === 'build'))) &&
  w.writes === (w.needs !== 'plan') &&
  typeof w.url === 'string' && w.url.startsWith('https://github.com/') &&
  w.url.endsWith(`/${w.repo}/issues/${w.number}`)

const parse = text => {
  try {
    return JSON.parse(text)
  } catch {
    return null
  }
}
const given = typeof args === 'string' ? parse(args) : args
const run = Array.isArray(given) ? given : []
if (run.length === 0 || !run.every(valid)) {
  return { refused: 'args must be the run array ./scripts/task-plan.sh printed, with at least one entry', results: [] }
}
const writers = run.filter(w => w.writes).map(w => w.repo)
if (new Set(writers).size !== writers.length) {
  return { refused: 'two entries that write in one repository; task-plan.sh starts one writer per repository', results: [] }
}

const brief = w =>
  `Prepare ${w.lane} #${w.number} in ${w.repo}: ${w.url}. It needs ${w.needs}, and ` +
  (w.writes ? 'it may become a change in a worktree.' : 'it only writes text, so start no worktree.')

const reviewBrief = (w, p) =>
  `Review the change in .kogut/fixes/${w.repo}/${p.slug}/, prepared for ${w.lane} #${w.number} in ${w.repo}: ${w.url}.`

const results = await pipeline(
  run,
  w => agent(brief(w), { agentType: 'kogut-fixer', phase: 'Prepare', label: `prepare ${w.repo}#${w.number}`, schema: PREPARED }),
  (p, w) => {
    if (!p) {
      log(`${w.repo}#${w.number}: the fixer returned nothing`)
      return { ...w, prepared: null, review: null }
    }
    if (p.outcome !== 'fix' && p.outcome !== 'build') return { ...w, prepared: p, review: null }
    if (!SLUG.test(p.slug)) {
      log(`${w.repo}#${w.number}: not reviewed, "${p.slug}" is not a fix slug`)
      return { ...w, prepared: p, review: null }
    }
    return agent(reviewBrief(w, p), { agentType: 'kogut-reviewer', phase: 'Review', label: `review ${w.repo}#${w.number}`, schema: VERDICT })
      .then(review => ({ ...w, prepared: p, review }))
  },
)

return { refused: null, results: results.map((r, i) => r || { ...run[i], prepared: null, review: null }) }
