export const meta = {
  name: 'kogut-agents',
  description: 'Run the agents agent-plan.sh put in run: ci-doctors, upgrade reviewers, scouts and fixers, a reviewer per change, at most limit at once',
  whenToUse: 'From /kogut only, with the plan ./scripts/agent-plan.sh printed as args',
  phases: [
    { title: 'Diagnose', detail: 'one kogut-ci-doctor per red workflow' },
    { title: 'Upgrades', detail: 'one kogut-upgrade-reviewer per major or shared update' },
    { title: 'Scout', detail: 'one kogut-scout per repository with room for ideas' },
    { title: 'Prepare', detail: 'one kogut-fixer per follow-up, task or feature' },
    { title: 'Review', detail: 'one kogut-reviewer per change a fixer left' },
  ],
}

const SLUG = /^[a-z0-9][a-z0-9-]{1,48}$/
const REPO = /^[A-Za-z0-9._-]+$/
const WORKFLOW = /^\.github\/workflows\/[A-Za-z0-9._-]+\.ya?ml$/
const PACKAGE = /^[@A-Za-z0-9._/-]+$/
const VERSION = /^[A-Za-z0-9.+-]+$/
const LANES = { task: ['start'], feature: ['plan', 'build'], 'follow-up': ['fix-ci', 'answer', 'refresh'] }
const CAUSES = ['credentials', 'infra', 'external', 'unknown']
const KINDS = ['feature', 'tests', 'ci', 'dx', 'docs', 'refactor']

const PREPARED = {
  type: 'object',
  properties: {
    outcome: { type: 'string', enum: ['fix', 'build', 'comment', 'answer', 'plan', 'stopped'] },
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

const DIAGNOSIS = {
  type: 'object',
  properties: {
    kind: { type: 'string', enum: ['external', 'regression', 'dependency', 'infra', 'flaky', 'unknown'] },
    cause: { type: 'string' },
    evidence: { type: 'string' },
    fix: { type: 'string' },
    fix_pr: { type: 'boolean' },
    retry: { type: 'string', enum: ['rerun', 'dispatch', 'none'] },
  },
  required: ['kind', 'cause', 'evidence', 'fix', 'fix_pr', 'retry'],
}

const UPGRADE = {
  type: 'object',
  properties: {
    breaking: { type: 'array', items: { type: 'string' } },
    verdicts: {
      type: 'array',
      items: {
        type: 'object',
        properties: {
          repo: { type: 'string' },
          number: { type: 'integer' },
          verdict: { type: 'string', enum: ['merge', 'owner'] },
          affected: { type: 'array', items: { type: 'string' } },
          reason: { type: 'string' },
        },
        required: ['repo', 'number', 'verdict', 'affected', 'reason'],
      },
    },
  },
  required: ['breaking', 'verdicts'],
}

const IDEAS = {
  type: 'object',
  properties: {
    ideas: {
      type: 'array',
      items: {
        type: 'object',
        properties: {
          key: { type: 'string' },
          title: { type: 'string' },
          kind: { type: 'string', enum: KINDS },
          size: { type: 'string', enum: ['S', 'M', 'L'] },
          why: { type: 'string' },
          sketch: { type: 'string' },
          files: { type: 'array', items: { type: 'string' } },
        },
        required: ['key', 'title', 'kind', 'size', 'why', 'sketch', 'files'],
      },
    },
  },
  required: ['ideas'],
}

const parse = text => {
  try {
    return JSON.parse(text)
  } catch {
    return null
  }
}

const github = (url, tail) => typeof url === 'string' && url.startsWith('https://github.com/') && url.endsWith(tail)
const repoOk = r => typeof r === 'string' && REPO.test(r)
const positive = n => Number.isInteger(n) && n > 0
const prOk = p => p !== null && typeof p === 'object' && repoOk(p.repo) && positive(p.number) && github(p.url, `/${p.repo}/pull/${p.number}`)

const valid = w => {
  if (w === null || typeof w !== 'object') return false
  if (w.role === 'ci-doctor') {
    return w.writes === false && repoOk(w.repo) && positive(w.run) && CAUSES.includes(w.cause) &&
      typeof w.path === 'string' && WORKFLOW.test(w.path) && github(w.url, `/${w.repo}/actions/runs/${w.run}`)
  }
  if (w.role === 'upgrade-reviewer') {
    const named = w.package === null ? w.to === null : typeof w.package === 'string' && PACKAGE.test(w.package) &&
      typeof w.to === 'string' && VERSION.test(w.to)
    return w.writes === false && named && Array.isArray(w.prs) && w.prs.length > 0 && w.prs.every(prOk)
  }
  if (w.role === 'scout') {
    return w.writes === false && repoOk(w.repo) && Number.isInteger(w.room) && w.room >= 1 && w.room <= 10
  }
  if (w.role === 'fixer') {
    const needs = Object.keys(LANES).includes(w.lane) ? LANES[w.lane] : []
    const kind = w.lane === 'follow-up' ? 'pull' : 'issues'
    return repoOk(w.repo) && positive(w.number) && needs.includes(w.needs) && w.writes === (w.needs !== 'plan') &&
      github(w.url, `/${w.repo}/${kind}/${w.number}`)
  }
  return false
}

const given = typeof args === 'string' ? parse(args) : args
const plan = given !== null && typeof given === 'object' && !Array.isArray(given) ? given : {}
const entries = Array.isArray(plan.run) ? plan.run : []
const limit = plan.limit

if (!Number.isInteger(limit) || limit < 1 || limit > 16 || entries.length === 0) {
  return { refused: 'args must be the plan ./scripts/agent-plan.sh printed, with a limit and at least one entry in run', results: [], skipped: [] }
}
const run = entries.filter(valid)
const skipped = entries.filter(w => !valid(w)).map(entry => ({
  entry,
  why: entry !== null && typeof entry === 'object' && typeof entry.role === 'string'
    ? `not a ${entry.role.slice(0, 40)} entry that agent-plan.sh prints`
    : 'not an entry that agent-plan.sh prints',
}))
const writers = run.filter(w => w.writes).map(w => w.repo)
if (new Set(writers).size !== writers.length) {
  return { refused: 'two entries that write in one repository; agent-plan.sh starts one writer per repository', results: [], skipped }
}
if (run.filter(w => w.role === 'fixer').length > limit) {
  return { refused: `more fixers than the limit of ${limit} per run`, results: [], skipped }
}
skipped.forEach(s => log(`skipped: ${s.why}`))

const prList = w => w.prs.map(p => `${p.repo} #${p.number}: ${p.url}`).join('; ')

const brief = w => {
  if (w.role === 'ci-doctor') {
    return `Diagnose the red workflow ${w.path} in ${w.repo}. Its latest failed run is ${w.run}: ${w.url}. Code read its cause as ${w.cause}.`
  }
  if (w.role === 'upgrade-reviewer') {
    const what = w.package === null ? 'the major update these PRs carry' : `${w.package} going to ${w.to}`
    return `Review ${what}, for these Dependabot PRs: ${prList(w)}.`
  }
  if (w.role === 'scout') {
    return `Propose up to ${w.room} ideas for ${w.repo}.`
  }
  if (w.lane === 'follow-up') {
    return `Follow up kogut's PR #${w.number} in ${w.repo}: ${w.url}. It needs ${w.needs}.`
  }
  return `Prepare ${w.lane} #${w.number} in ${w.repo}: ${w.url}. It needs ${w.needs}, and ` +
    (w.writes ? 'it may become a change in a worktree.' : 'it only writes text, so start no worktree.')
}

const reviewBrief = (w, p) => w.lane === 'follow-up'
  ? `Review the follow-up in .kogut/fixes/${w.repo}/${p.slug}/ for kogut's PR #${w.number} in ${w.repo}: ${w.url}. It needs ${w.needs}.`
  : `Review the change in .kogut/fixes/${w.repo}/${p.slug}/, prepared for ${w.lane} #${w.number} in ${w.repo}: ${w.url}.`

const name = w => w.role === 'fixer' ? `${w.lane} ${w.repo}#${w.number}`
  : w.role === 'ci-doctor' ? `diagnose ${w.repo} ${w.path.split('/').pop()}`
  : w.role === 'scout' ? `ideas ${w.repo}`
  : `upgrade ${w.key}`

const work = async w => {
  if (w.role === 'ci-doctor') {
    const result = await agent(brief(w), { agentType: 'kogut-ci-doctor', phase: 'Diagnose', label: name(w), schema: DIAGNOSIS })
    return { ...w, result, review: null }
  }
  if (w.role === 'upgrade-reviewer') {
    const result = await agent(brief(w), { agentType: 'kogut-upgrade-reviewer', phase: 'Upgrades', label: name(w), schema: UPGRADE })
    return { ...w, result, review: null }
  }
  if (w.role === 'scout') {
    const result = await agent(brief(w), { agentType: 'kogut-scout', phase: 'Scout', label: name(w), schema: IDEAS })
    return { ...w, result, review: null }
  }
  const result = await agent(brief(w), { agentType: 'kogut-fixer', phase: 'Prepare', label: name(w), schema: PREPARED })
  if (!result) {
    log(`${name(w)}: the fixer returned nothing`)
    return { ...w, result: null, review: null }
  }
  if (!['fix', 'build'].includes(result.outcome)) return { ...w, result, review: null }
  if (!SLUG.test(result.slug)) {
    log(`${name(w)}: not reviewed, "${result.slug}" is not a fix slug`)
    return { ...w, result, review: null }
  }
  const review = await agent(reviewBrief(w, result), { agentType: 'kogut-reviewer', phase: 'Review', label: `review ${w.repo}#${w.number}`, schema: VERDICT })
  return { ...w, result, review }
}

const results = run.map(() => null)
let next = 0
const worker = async () => {
  while (next < run.length) {
    const i = next++
    try {
      results[i] = await work(run[i])
    } catch {
      log(`${name(run[i])}: failed`)
    }
  }
}
await Promise.all(Array.from({ length: Math.min(limit, run.length) }, worker))

return { refused: null, results: results.map((r, i) => r || { ...run[i], result: null, review: null }), skipped }
