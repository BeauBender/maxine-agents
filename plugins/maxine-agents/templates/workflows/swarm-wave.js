// plugins/maxine-agents/templates/workflows/swarm-wave.js -- one swarm wave as a Workflow
// script (LOOP110, #176). Selected by `swarm.engine: workflow` (`lane-task.sh engine`);
// the default `prose` engine never runs it. The orchestrator runs it through the
// Workflow tool with `scriptPath` pointing at this file and
//
//   args = {
//     pluginRoot: '<the installed maxine-agents root, what ${CLAUDE_PLUGIN_ROOT} resolves to>',
//     cards: [{ id: '<card id>', brief: '<spawn-brief.sh implementer output>', model: '<tier>' }, ...],
//     passes: ['correctness', 'security', 'spec'],   // optional; a subset of these three (default: all)
//   }
//
// Shape: parallel implementers (one per card, each in its own worktree) -> the review
// panel per card as its implementer returns (no barrier between cards) -> return. The
// script stops where the panel stops: it writes no review stamp, touches no queue, merges
// nothing and names no repository. Its result is one row per card,
//
//   { id, verdict, branch, head, reports: { correctness, security, spec }, reason? }
//
// with the passes' verbatim report texts, and the ORCHESTRATOR does what the panel's
// step 4 does in prose: `review-stamp.sh write` from those reports, then `merge-queue.sh
// add` + `process-one`, serially in wave order. Keeping the stamp out of the script is
// deliberate: a report text is untrusted model output, and an agent that received it in
// its prompt and then wrote the stamp could be steered into forging a clean one.
//
// Verdicts: `clean` (queue-ready: every report counted zero Blocker and zero Important
// bullets and agreed with its reviewer's own count), `rework` (a finding is open, or a
// report is mis-shaped / disagrees with its reviewer's count), `panel-incomplete` (a pass
// returned nothing: re-run the panel), `stuck` (the implementer gave up, or returned a
// branch / head that failed validation) and `lost` (a stage threw).
//
// UNVERIFIED (LOOP277): written without a real Workflow run. The agent() options
// `isolation: 'worktree'` and `phase:`, the multi-stage `pipeline(items, s1, s2)` form and
// the `scriptPath` rule (a session without Read is rejected) are not confirmed against the
// public workflows page; check them against a real run or the /workflow-authoring
// reference before production use. The harness stubs them, so it proves this script's logic only.
//
// Validation before any value reaches a prompt or a row: a card id is
// /^[A-Z][A-Z0-9]*-?[0-9]+$/ (checked up front for every card), a head is a full 40-hex
// sha, a branch is /^[A-Za-z0-9._\/-]+$/ with no `..` and no leading `-`. Report texts
// are counted here (the rule review-stamp.sh applies: `- B<n>` / `- I<n>` bullets under a
// `### Blockers` / `### Important` heading) and are returned, never pasted into a prompt.
export const meta = {
  name: 'swarm-wave',
  description: 'One swarm wave: parallel implementers per card, then the review panel per card; returns queue-ready rows for the orchestrator',
  phases: [
    { title: 'Implement', detail: 'one implementer per card, each in its own worktree' },
    { title: 'Review', detail: 'the review panel on each branch as its implementer returns' },
  ],
}

const CARD_ID = /^[A-Z][A-Z0-9]*-?[0-9]+$/
const SHA40 = /^[0-9a-f]{40}$/
const REF = /^[A-Za-z0-9._\/-]+$/
const PASSES = ['correctness', 'security', 'spec']

const root = args && typeof args.pluginRoot === 'string' ? args.pluginRoot : ''
const cards = args && Array.isArray(args.cards) ? args.cards : []
if (!root || cards.length === 0 || cards.some(c => !c || typeof c.id !== 'string' || typeof c.brief !== 'string')) {
  throw new Error('swarm-wave: args must be {pluginRoot, cards: [{id, brief, model?}, ...]}; spawn-brief.sh builds each brief')
}
const badIds = cards.filter(c => !CARD_ID.test(c.id)).map(c => JSON.stringify(c.id))
if (badIds.length > 0) {
  throw new Error('swarm-wave: card id must match ' + CARD_ID.source + '; refused: ' + badIds.join(', '))
}
let passes = PASSES
if (args.passes !== undefined) {
  if (!Array.isArray(args.passes) || args.passes.length === 0 || args.passes.some(p => PASSES.indexOf(p) < 0)) {
    throw new Error('swarm-wave: args.passes must be a non-empty subset of ' + PASSES.join(', '))
  }
  passes = PASSES.filter(p => args.passes.indexOf(p) >= 0)
}

const IMPL_SCHEMA = {
  type: 'object',
  required: ['branch', 'head', 'outcome'],
  properties: {
    branch: { type: 'string' },
    head: { type: 'string' },
    outcome: { type: 'string', enum: ['done', 'stuck'] },
    summary: { type: 'string' },
  },
}
const REVIEW_SCHEMA = {
  type: 'object',
  required: ['report', 'blockers', 'importants'],
  properties: {
    report: { type: 'string' },
    blockers: { type: 'integer' },
    importants: { type: 'integer' },
    notes: { type: 'integer' },
  },
}

// safeRef(branch) -- a plain ref name: the allowed alphabet, no `..`, no leading `-`
// (an option when pasted), no leading or trailing `/`.
function safeRef(b) {
  return typeof b === 'string' && b.length > 0 && b.length <= 255 && REF.test(b)
    && b.indexOf('..') < 0 && b[0] !== '-' && b[0] !== '/' && b[b.length - 1] !== '/'
}

// countIds(report, heading, letter) -- the bullet ids under a heading, review-stamp.sh's
// `_rs_ids` rule: the heading is any `##`..`####` line whose text, after stripping `#`,
// spaces and `*`, starts with <heading>; an item is a `- B1`, `* B1`, `+ B1` or `1. B1`
// bullet (indented and bold allowed). The section runs until the next heading of the same
// or a higher level, so a deeper sub-heading inside it does not end it (LOOP277).
// Tolerant on purpose: a report that merely looks different must not read as clean.
function countIds(report, heading, letter) {
  const lines = String(report).split('\n')
  const item1 = new RegExp('^[ \\t]*[-*+][ \\t]+\\**' + letter + '[0-9]+')
  const item2 = new RegExp('^[ \\t]*[0-9]+\\.[ \\t]+\\**' + letter + '[0-9]+')
  let insec = false
  let secDepth = 0
  let n = 0
  for (const line of lines) {
    if (/^#+/.test(line)) {
      let depth = 0
      let t = line
      while (t[0] === '#') { depth++; t = t.slice(1) }
      if (insec && depth > secDepth) continue
      t = t.replace(/^[ \t*]+/, '')
      insec = depth >= 2 && depth <= 4 && t.indexOf(heading) === 0
      secDepth = insec ? depth : 0
      continue
    }
    if (insec && (item1.test(line) || item2.test(line))) n++
  }
  return n
}

// reportIssues(report, reviewed, pass, card, head7) -- why a report is not queue-ready as
// returned: counted Blocker / Important bullets, a count that disagrees with the
// reviewer's own, a missing or conflicting Verdict line, a first line not bound to this
// card and head. Empty when the report counts clean.
function reportIssues(report, reviewed, pass, card, head7) {
  const issues = []
  const text = String(report)
  const firstLine = text.split('\n')[0].trim()
  if (firstLine !== '## review-' + pass + ' -- ' + card.id + ' @ ' + head7) issues.push(pass + ': first line is not bound to ' + card.id + ' @ ' + head7)
  const verdicts = text.split('\n')
    .map(l => (l.match(/^[ \t]*\**Verdict:\**[ \t]*(BLOCK|ACCEPT-WITH-FINDINGS|CLEAN)/) || [])[1])
    .filter(Boolean)
  const distinct = verdicts.filter((v, i) => verdicts.indexOf(v) === i)
  if (distinct.length !== 1) issues.push(pass + ': ' + (distinct.length === 0 ? 'no' : 'conflicting') + ' Verdict line')
  const nb = countIds(text, 'Blockers', 'B')
  const ni = countIds(text, 'Important', 'I')
  if (nb > 0) issues.push(pass + ': ' + nb + ' Blocker bullet(s) counted')
  if (ni > 0) issues.push(pass + ': ' + ni + ' Important bullet(s) counted')
  if (nb !== reviewed.blockers || ni !== reviewed.importants) {
    issues.push(pass + ': counted B=' + nb + ' I=' + ni + ' but the reviewer reported B=' + reviewed.blockers + ' I=' + reviewed.importants)
  }
  if (distinct.length === 1) {
    const v = distinct[0]
    if (v === 'BLOCK' && nb === 0) issues.push(pass + ': Verdict BLOCK with no Blocker bullet')
    if (v !== 'BLOCK' && nb > 0) issues.push(pass + ': Verdict ' + v + ' with Blocker bullets')
    if (v === 'CLEAN' && ni > 0) issues.push(pass + ': Verdict CLEAN with Important bullets')
    if (v === 'ACCEPT-WITH-FINDINGS' && ni === 0) issues.push(pass + ': Verdict ACCEPT-WITH-FINDINGS with no Important bullet')
  }
  return issues
}

// The base ref exactly as /maxine-agents:review step 1 resolves it (a full ref, LOOP191).
const BASE_SNIPPET = 'BASE=$(git symbolic-ref -q refs/remotes/origin/HEAD || echo refs/remotes/origin/main)'

// reviewPrompt(card, impl, pass) -- card.id, impl.branch and impl.head are validated
// before this is called; nothing else from an implementer's output enters the prompt.
function reviewPrompt(card, impl, pass) {
  const head7 = impl.head.slice(0, 7)
  return [
    'Read ' + root + '/docs/reviewer-preamble.md first and follow it as your standing instructions,',
    'then ' + root + '/agents/review-' + pass + '.md for the ' + pass + ' pass. You are that pass of the review panel.',
    'Review card ' + card.id + ': branch ' + impl.branch + ', head ' + impl.head + ' (' + head7 + ').',
    'Resolve the base with `git fetch origin -q; ' + BASE_SNIPPET + '` and diff `$BASE...' + impl.head + '`.',
    'Create your own detached scratch worktree of the head for proofs with `WT=$("' + root + '/scripts/worktree-sweep.sh" make-review ' + pass + ' ' + impl.head + ')`',
    '(never a hand-written `git worktree add`: only a worktree make-review marked is ever removed), run every proof in "$WT" and leave it:',
    'the stamp at this head and the worktree sweep remove it. Read-only on the branch and the repository: no commit, no push, no stamp.',
    'Return report = your full report text, whose first line is `## review-' + pass + ' -- ' + card.id + ' @ ' + head7 + '`',
    'and which carries one `Verdict: BLOCK | ACCEPT-WITH-FINDINGS | CLEAN` line, `### Blockers` / `### Important` / `### Notes` sections',
    'with `- B1` / `- I1` / `- N1` bullets, plus the counts of those Blocker, Important and Note bullets.',
  ].join('\n')
}

phase('Implement')
const reviewed = await pipeline(
  cards,
  (card) => {
    const opts = { label: card.id, phase: 'Implement', isolation: 'worktree', schema: IMPL_SCHEMA }
    if (typeof card.model === 'string' && card.model) opts.model = card.model
    return agent(card.brief, opts)
  },
  async (impl, card) => {
    if (!impl) return { card, verdict: 'lost', reason: 'implementer returned nothing' }
    if (impl.outcome !== 'done') return { card, verdict: 'stuck', reason: impl.outcome === 'stuck' ? 'implementer reported stuck' : 'implementer reported an unknown outcome' }
    if (!SHA40.test(String(impl.head))) return { card, verdict: 'stuck', reason: 'head is not a full 40-hex sha' }
    if (!safeRef(impl.branch)) return { card, verdict: 'stuck', reason: 'branch is not a plain ref name' }
    const safe = { branch: impl.branch, head: impl.head }
    const head7 = safe.head.slice(0, 7)
    // The verdict needs all of this card's passes together: a barrier per card, not per wave.
    const results = await parallel(passes.map(pass => () =>
      agent(reviewPrompt(card, safe, pass), { label: card.id + ' ' + pass, phase: 'Review', schema: REVIEW_SCHEMA })))
    const reports = {}
    const issues = []
    let incomplete = false
    passes.forEach((pass, i) => {
      const r = results[i]
      if (!r || typeof r.report !== 'string') { incomplete = true; return }
      reports[pass] = r.report
      issues.push.apply(issues, reportIssues(r.report, r, pass, card, head7))
    })
    if (incomplete) return { card, verdict: 'panel-incomplete', branch: safe.branch, head: safe.head, reports, reason: 'a pass returned nothing' }
    if (issues.length > 0) return { card, verdict: 'rework', branch: safe.branch, head: safe.head, reports, reason: issues.join('; ') }
    return { card, verdict: 'clean', branch: safe.branch, head: safe.head, reports }
  },
)

const rows = []
for (let i = 0; i < cards.length; i++) {
  const r = reviewed[i]
  if (!r) {
    log('swarm-wave: ' + cards[i].id + ' dropped (a stage threw); left for the orchestrator')
    rows.push({ id: cards[i].id, verdict: 'lost', branch: null, head: null, reports: {}, reason: 'a stage threw' })
    continue
  }
  if (r.verdict !== 'clean') log('swarm-wave: ' + r.card.id + ' is ' + r.verdict + (r.reason ? ' (' + r.reason + ')' : ''))
  const row = { id: r.card.id, verdict: r.verdict, branch: r.branch || null, head: r.head || null, reports: r.reports || {} }
  if (r.reason) row.reason = r.reason
  rows.push(row)
}
return rows
