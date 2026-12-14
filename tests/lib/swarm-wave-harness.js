'use strict'
// tests/lib/swarm-wave-harness.js -- node harness for a Workflow script (LOOP110, #176).
// Run by tests/check-swarm-wave-workflow.sh: `node swarm-wave-harness.js <template.js>`.
//
// Loads the script with the Workflow globals stubbed (agent, parallel, pipeline, phase,
// log, args, budget, workflow), runs a two-card wave under several scenarios and prints one
// `ok - ` / `FAIL - ` row per assertion; exit 1 when any failed. The stubs follow the
// documented semantics (https://code.claude.com/docs/en/workflows.md): pipeline() runs each
// item through every stage with no barrier between items and drops a throwing item to
// null; parallel() awaits every thunk and turns a throw into null; an agent() with a
// schema returns an object. No real agent runs: the Workflow and Task tools are harness
// tools, never reached here.
const fs = require('fs')

const file = process.argv[2]
if (!file) {
  console.log('FAIL - usage: swarm-wave-harness.js <template.js>')
  process.exit(1)
}
const src = fs.readFileSync(file, 'utf8')

let fail = 0
function ok(m) { console.log('ok - ' + m) }
function bad(m) { fail++; console.log('FAIL - ' + m) }
function assert(cond, m) { if (cond) ok(m); else bad(m) }

// ---------------------------------------------------------------------------
// 1. meta: the first statement, a pure literal with name / description / phases
// ---------------------------------------------------------------------------
const withoutComments = src.replace(/\/\*[\s\S]*?\*\//g, '').replace(/^[ \t]*\/\/.*$/gm, '').trim()
assert(withoutComments.startsWith('export const meta = {'), 'meta: `export const meta = {` is the first statement')

const metaMatch = src.match(/^export const meta = (\{[\s\S]*?\n\})\s*$/m)
let meta = null
if (!metaMatch) {
  bad('meta: literal found (an object literal closed by a `}` line)')
} else {
  const literal = metaMatch[1]
  const stripped = literal.replace(/'(?:[^'\\\n]|\\.)*'|"(?:[^"\\\n]|\\.)*"/g, '""')
  const impure = []
  if (/`/.test(literal)) impure.push('template literal')
  if (/[()]/.test(stripped)) impure.push('call or grouping')
  if (/\.\.\./.test(stripped)) impure.push('spread')
  if (/=>/.test(stripped)) impure.push('arrow function')
  // Every identifier left after the strings go must be an object key (followed by `:`) or a
  // literal keyword; numbers are blanked first so `1e3` is not read as the identifier `e3`.
  const noNumbers = stripped.replace(/\b\d+(\.\d+)?([eE][+-]?\d+)?\b/g, '0')
  const bare = []
  const identRe = /[A-Za-z_$][\w$]*/g
  let im
  while ((im = identRe.exec(noNumbers)) !== null) {
    if (/^(true|false|null)$/.test(im[0])) continue
    const after = noNumbers.slice(identRe.lastIndex).match(/^\s*(\S)/)
    if (!after || after[1] !== ':') bare.push(im[0])
  }
  if (bare.length) impure.push('bare identifier(s): ' + bare.join(', '))
  assert(impure.length === 0, 'meta: pure literal (no variable, call, spread or template)' + (impure.length ? ' -- ' + impure.join('; ') : ''))
  try {
    meta = new Function('return (' + literal + ')')()
  } catch (e) {
    bad('meta: literal evaluates (' + e.message + ')')
  }
}
if (meta) {
  assert(typeof meta.name === 'string' && meta.name.length > 0, 'meta.name is a non-empty string')
  assert(typeof meta.description === 'string' && meta.description.length > 0, 'meta.description is a non-empty string')
  assert(Array.isArray(meta.phases) && meta.phases.length > 0 && meta.phases.every(p => p && typeof p.title === 'string' && typeof p.detail === 'string'),
    'meta.phases lists {title, detail} entries')
}

// ---------------------------------------------------------------------------
// 2. static guards on the source: the script ends at the panel
// ---------------------------------------------------------------------------
// The header comment may explain what the script does NOT do; the guards read the code.
const code = withoutComments
for (const banned of ['gh pr merge', 'gh pr create', '--no-verify', 'Date.now', 'Math.random', 'new Date()', 'require(', 'process.', 'github.com/']) {
  assert(!code.includes(banned), 'source never contains `' + banned + '`')
}
assert(!/\bgit push\b/.test(code.replace(/no git push/g, '')), 'source never issues a git push of its own')
assert(/\bargs\b/.test(code), 'source reads its cards from `args`')
assert(!code.includes('review-stamp.sh'), 'source never writes the review stamp (the orchestrator does, from the returned reports)')
assert(!code.includes('merge-queue.sh'), 'source never drives the merge queue (the orchestrator does, serially)')

// ---------------------------------------------------------------------------
// 3. run the body under stubs
// ---------------------------------------------------------------------------
const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor
const body = src.replace(/^export const meta = /m, 'const meta = ')

const SHA = { FIX1: '1'.repeat(40), FIX2: '2'.repeat(40) }
const HOSTILE_BRANCH = 'lane/x; gh pr merge --admin'
const HOSTILE_HEAD = 'abc1234$(touch /tmp/pwn)'
const REPORT_MARK = 'REPORT-TEXT-MARKER'

// cleanReport(pass, id, head7, opts) -- a report in the contract's shape; opts add bullets
// or change the Verdict line.
function cleanReport(pass, id, head7, opts) {
  opts = opts || {}
  const lines = ['## review-' + pass + ' -- ' + id + ' @ ' + head7]
  lines.push('Verdict: ' + (opts.verdict || 'CLEAN'))
  lines.push('### Blockers')
  if (opts.nested === 'Blockers') lines.push('#### Detail')
  for (let i = 1; i <= (opts.blockers || 0); i++) lines.push('- B' + i + ' a proven break -- Proof: x -- Fix: y')
  lines.push(opts.impHeading || '### Important')
  if (opts.nested === 'Important') lines.push('#### Detail')
  for (let i = 1; i <= (opts.importants || 0); i++) lines.push((opts.bold ? '- **I' + i + '**' : '- I' + i) + ' a proven defect -- Proof: x -- Fix: y')
  lines.push('### Notes (max 5)')
  lines.push('- N1 ' + REPORT_MARK + ' ' + pass)
  lines.push('Counted: 1 notes total, 0 unproven observations dropped')
  return lines.join('\n')
}

// makeRuntime(scenario) -- scenario.impl(card) overrides an implementer's return value;
// scenario.review(label, card, head7) overrides a reviewer's return value.
function makeRuntime(scenario) {
  const rt = { calls: [], phases: [], logs: [], inFlight: {}, maxInFlight: {} }
  let seq = 0
  let currentPhase = null
  const settle = () => new Promise(resolve => setImmediate(resolve))
  async function agent(prompt, opts) {
    opts = opts || {}
    const phase = opts.phase || currentPhase
    const call = { seq: seq++, prompt: String(prompt), opts, phase, label: opts.label || '' }
    rt.calls.push(call)
    rt.inFlight[phase] = (rt.inFlight[phase] || 0) + 1
    rt.maxInFlight[phase] = Math.max(rt.maxInFlight[phase] || 0, rt.inFlight[phase])
    await settle()
    await settle()
    rt.inFlight[phase] -= 1
    call.done = seq++
    if (phase === 'Implement') {
      const id = call.label
      if (scenario.impl && scenario.impl[id] !== undefined) return scenario.impl[id]
      return { branch: 'worktree-agent-' + id.toLowerCase(), head: SHA[id], outcome: 'done', summary: 'did it' }
    }
    if (phase === 'Review') {
      const parts = call.label.split(' ')
      const id = parts[0]
      const pass = parts[1]
      const head7 = SHA[id].slice(0, 7)
      if (scenario.review && scenario.review[call.label] !== undefined) {
        const o = scenario.review[call.label]
        if (o === null) return null
        return { report: cleanReport(pass, id, head7, o.text || {}), blockers: o.blockers || 0, importants: o.importants || 0, notes: 1 }
      }
      return { report: cleanReport(pass, id, head7), blockers: 0, importants: 0, notes: 1 }
    }
    return 'text'
  }
  async function pipeline(items, ...stages) {
    if (items.length > 4096) throw new Error('pipeline: more than 4096 items')
    return Promise.all(items.map(async (item, i) => {
      let prev = item
      for (const stage of stages) {
        try { prev = await stage(prev, item, i) } catch (e) { return null }
      }
      return prev
    }))
  }
  async function parallel(thunks) {
    return Promise.all(thunks.map(t => Promise.resolve().then(t).catch(() => null)))
  }
  function phase(title) { currentPhase = title; rt.phases.push(title) }
  function log(m) { rt.logs.push(String(m)) }
  const budget = { total: null, spent: () => 0, remaining: () => Infinity }
  async function workflow() { throw new Error('nested workflow not available in the harness') }
  rt.run = async (args) => {
    const fn = new AsyncFunction('agent', 'parallel', 'pipeline', 'phase', 'log', 'args', 'budget', 'workflow', body)
    return fn(agent, parallel, pipeline, phase, log, args, budget, workflow)
  }
  rt.reviewsFor = id => rt.calls.filter(c => c.phase === 'Review' && c.label.startsWith(id + ' '))
  return rt
}

const CARDS = [
  { id: 'FIX1', brief: 'brief for FIX1', model: 'sonnet' },
  { id: 'FIX2', brief: 'brief for FIX2' },
]
const ARGS = { pluginRoot: '/plugins/maxine-agents', cards: CARDS }

async function runScenario(name, scenario, args) {
  const rt = makeRuntime(scenario)
  let result = null
  try {
    result = await rt.run(args || ARGS)
    ok(name + ': the script ran to completion')
  } catch (e) {
    bad(name + ': the script ran to completion (' + e.message + ')')
  }
  rt.result = result
  rt.row = id => Array.isArray(result) ? result.find(r => r && r.id === id) : undefined
  return rt
}

async function main() {
  // --- A: both cards clean -> two queue-ready rows ---------------------------
  let rt = await runScenario('clean wave', {})
  const impl = rt.calls.filter(c => c.phase === 'Implement')
  const review = rt.calls.filter(c => c.phase === 'Review')
  assert(impl.length === 2 && CARDS.every(c => impl.some(k => k.prompt === c.brief)), 'both implementers ran, each with its card\'s brief as the prompt')
  assert(impl.every(k => k.opts.isolation === 'worktree'), 'every implementer runs with isolation: worktree')
  assert(impl.some(k => k.label === 'FIX1' && k.opts.model === 'sonnet') && impl.some(k => k.label === 'FIX2' && !('model' in k.opts)),
    'a card\'s model reaches its implementer; a card without one inherits the session model')
  assert(rt.maxInFlight.Implement === 2, 'the two implementers ran at the same time (no barrier between cards)')
  for (const c of CARDS) {
    const mine = rt.reviewsFor(c.id)
    const myImpl = impl.find(k => k.label === c.id)
    assert(mine.length === 3 && ['correctness', 'security', 'spec'].every(p => mine.some(k => k.label === c.id + ' ' + p)),
      c.id + ' got its review stage: correctness, security and spec passes')
    assert(myImpl && mine.every(k => k.seq > myImpl.done), c.id + ': its review started only after its implementer returned')
    assert(mine.every(k => k.prompt.includes('reviewer-preamble.md') && k.prompt.includes(SHA[c.id])), c.id + ': each reviewer is briefed with the preamble and the head')
  }
  assert(rt.calls.every(c => c.phase === 'Implement' || c.phase === 'Review'), 'no agent runs after the panel: no queue or stamp agent')
  assert(rt.calls.every(c => !c.prompt.includes(REPORT_MARK)), 'no report text is ever pasted into an agent prompt')
  assert(rt.phases[0] === 'Implement', 'phase() marks Implement first')
  if (meta) {
    const used = new Set(rt.phases.concat(rt.calls.map(c => c.phase)))
    assert(meta.phases.every(p => used.has(p.title)), 'every meta.phases title is used by a phase() call or an agent\'s phase option')
    assert([...used].every(t => meta.phases.some(p => p.title === t)), 'every phase used has a meta.phases entry')
  }
  assert(Array.isArray(rt.result) && rt.result.length === 2 && rt.result.map(r => r.id).join(',') === 'FIX1,FIX2', 'the result has one row per card, in wave order')
  for (const c of CARDS) {
    const row = rt.row(c.id)
    assert(row && row.verdict === 'clean', c.id + ': row is queue-ready (`clean`)')
    assert(row && row.branch === 'worktree-agent-' + c.id.toLowerCase() && row.head === SHA[c.id], c.id + ': row carries the validated branch and head')
    assert(row && row.reports && ['correctness', 'security', 'spec'].every(p => typeof row.reports[p] === 'string'
      && row.reports[p].split('\n')[0] === '## review-' + p + ' -- ' + c.id + ' @ ' + SHA[c.id].slice(0, 7)),
      c.id + ': row returns the three verbatim reports, each bound to the card and head')
  }

  // --- B: an open Blocker -> rework, the clean card still ready --------------
  rt = await runScenario('open Blocker', { review: { 'FIX1 correctness': { text: { blockers: 1, verdict: 'BLOCK' }, blockers: 1 } } })
  let row = rt.row('FIX1')
  assert(row && row.verdict === 'rework' && /Blocker/.test(row.reason || ''), 'a counted Blocker bullet makes the card `rework`, with the reason')
  assert(row && row.reports && /- B1 /.test(row.reports.correctness), 'the rework row carries the report with the finding')
  assert(rt.row('FIX2') && rt.row('FIX2').verdict === 'clean', 'the other card is still queue-ready')
  assert(rt.logs.some(l => l.includes('FIX1') && l.includes('rework')), 'the rework is logged, not silent')

  // --- C: an open Important -> rework, not queue-ready -----------------------
  rt = await runScenario('open Important', { review: { 'FIX2 spec': { text: { importants: 1, verdict: 'ACCEPT-WITH-FINDINGS' }, importants: 1 } } })
  row = rt.row('FIX2')
  assert(row && row.verdict === 'rework' && /Important/.test(row.reason || ''), 'a counted Important bullet makes the card `rework`, never queue-ready')

  // --- D: a stuck implementer -> stuck, no review ----------------------------
  rt = await runScenario('stuck implementer', { impl: { FIX1: { branch: 'worktree-agent-fix1', head: SHA.FIX1, outcome: 'stuck', summary: 'gave up' } } })
  row = rt.row('FIX1')
  assert(row && row.verdict === 'stuck', 'an implementer that reports stuck yields a `stuck` row')
  assert(rt.reviewsFor('FIX1').length === 0, 'a stuck card gets no review agents')
  assert(rt.reviewsFor('FIX2').length === 3 && rt.row('FIX2').verdict === 'clean', 'the other card is reviewed and queue-ready')

  // --- E: a null reviewer -> panel-incomplete --------------------------------
  rt = await runScenario('null reviewer', { review: { 'FIX1 security': null } })
  row = rt.row('FIX1')
  assert(row && row.verdict === 'panel-incomplete', 'a pass that returned nothing makes the card `panel-incomplete`')
  assert(row && row.branch === 'worktree-agent-fix1' && row.head === SHA.FIX1, 'the panel-incomplete row keeps branch and head so the panel can be re-run')
  assert(row && row.reports && typeof row.reports.correctness === 'string' && !('security' in row.reports), 'the panel-incomplete row carries the passes that did return')

  // --- F: counts disagree with the text -> rework -----------------------------
  rt = await runScenario('reviewer count disagrees', { review: { 'FIX1 correctness': { text: {}, blockers: 1 } } })
  row = rt.row('FIX1')
  assert(row && row.verdict === 'rework' && /reported B=1/.test(row.reason || ''), 'a clean text whose reviewer reports a Blocker is `rework` (counts disagree)')
  rt = await runScenario('bullets the reviewer did not count', { review: { 'FIX1 spec': { text: { importants: 1, verdict: 'ACCEPT-WITH-FINDINGS' }, importants: 0 } } })
  row = rt.row('FIX1')
  assert(row && row.verdict === 'rework' && /Important bullet/.test(row.reason || ''), 'an Important bullet the reviewer reported as 0 is still `rework` (the text decides)')
  rt = await runScenario('a Blocker bullet the reviewer did not count', { review: { 'FIX2 correctness': { text: { blockers: 1, verdict: 'CLEAN' }, blockers: 0 } } })
  row = rt.row('FIX2')
  assert(row && row.verdict === 'rework' && /Blocker bullet/.test(row.reason || ''), 'a Blocker bullet the reviewer reported as 0 under Verdict: CLEAN is still `rework` (the text decides)')
  rt = await runScenario('verdict without a bullet', { review: { 'FIX1 security': { text: { verdict: 'BLOCK' }, blockers: 0 } } })
  row = rt.row('FIX1')
  assert(row && row.verdict === 'rework' && /BLOCK with no Blocker/.test(row.reason || ''), 'a Verdict: BLOCK with no Blocker bullet is `rework` (the stamp would refuse it too)')

  // --- G: hostile implementer output never reaches a prompt or a row ---------
  rt = await runScenario('hostile branch', { impl: { FIX1: { branch: HOSTILE_BRANCH, head: SHA.FIX1, outcome: 'done' } } })
  row = rt.row('FIX1')
  assert(row && row.verdict === 'stuck' && /branch/.test(row.reason || ''), 'a branch like `' + HOSTILE_BRANCH + '` is refused as `stuck`')
  assert(rt.reviewsFor('FIX1').length === 0 && rt.calls.every(c => !c.prompt.includes(HOSTILE_BRANCH)), 'the hostile branch reaches no prompt')
  assert(!JSON.stringify(rt.result).includes(HOSTILE_BRANCH), 'the hostile branch reaches no result row')
  rt = await runScenario('hostile head', { impl: { FIX2: { branch: 'worktree-agent-fix2', head: HOSTILE_HEAD, outcome: 'done' } } })
  row = rt.row('FIX2')
  assert(row && row.verdict === 'stuck' && /head/.test(row.reason || ''), 'a head like `' + HOSTILE_HEAD + '` is refused as `stuck`')
  assert(rt.calls.every(c => !c.prompt.includes('touch /tmp/pwn')) && !JSON.stringify(rt.result).includes('touch /tmp/pwn'), 'the hostile head reaches no prompt and no row')
  for (const b of ['-x', 'a/../b', 'a..b', '/abs', 'trail/', 'sp ace', '1'.repeat(300)]) {
    rt = await runScenario('branch ' + JSON.stringify(b.slice(0, 12)), { impl: { FIX1: { branch: b, head: SHA.FIX1, outcome: 'done' } } })
    row = rt.row('FIX1')
    assert(row && row.verdict === 'stuck', 'branch ' + JSON.stringify(b.slice(0, 12)) + ' is refused')
  }
  rt = await runScenario('short head', { impl: { FIX1: { branch: 'ok', head: 'abc1234', outcome: 'done' } } })
  assert(rt.row('FIX1') && rt.row('FIX1').verdict === 'stuck', 'a 7-char head is refused (a full 40-hex sha is required)')
  rt = await runScenario('upper-case head', { impl: { FIX1: { branch: 'ok', head: 'A'.repeat(40), outcome: 'done' } } })
  assert(rt.row('FIX1') && rt.row('FIX1').verdict === 'stuck', 'an upper-case head is refused')

  // --- H: args are validated before any agent runs ---------------------------
  async function expectThrow(name, args, re) {
    const r = makeRuntime({})
    let threw = null
    try { await r.run(args) } catch (e) { threw = e }
    assert(threw && re.test(threw.message), name + ' throws (' + (threw ? threw.message.slice(0, 60) : 'no error') + ')')
    assert(r.calls.length === 0, name + ': no agent is spawned')
  }
  await expectThrow('missing args', undefined, /args/)
  await expectThrow('a card id with shell text', { pluginRoot: '/p', cards: [{ id: 'FIX1; rm -rf x', brief: 'b' }] }, /card id/)
  await expectThrow('a lower-case card id', { pluginRoot: '/p', cards: [{ id: 'fix1', brief: 'b' }] }, /card id/)
  await expectThrow('an unknown pass', { pluginRoot: '/p', cards: CARDS, passes: ['correctness', 'bogus'] }, /passes/)
  await expectThrow('an empty passes list', { pluginRoot: '/p', cards: CARDS, passes: [] }, /passes/)
  rt = await runScenario('a subset of passes', {}, { pluginRoot: '/p', cards: CARDS, passes: ['spec', 'correctness'] })
  assert(rt.reviewsFor('FIX1').map(c => c.label.split(' ')[1]).sort().join(',') === 'correctness,spec', 'args.passes narrows the panel to the named passes')
  assert(rt.row('FIX1') && rt.row('FIX1').verdict === 'clean' && Object.keys(rt.row('FIX1').reports).sort().join(',') === 'correctness,spec', 'the row returns only the passes that ran')

  // --- I: LOOP277 follow-ups ---------------------------------------------------
  // item 1: a nested sub-heading must not end the section early
  rt = await runScenario('bullet under a nested sub-heading (Blockers)', { review: { 'FIX1 correctness': { text: { blockers: 1, nested: 'Blockers', verdict: 'CLEAN' }, blockers: 0 } } })
  row = rt.row('FIX1')
  assert(row && row.verdict === 'rework' && /Blocker bullet/.test(row.reason || ''), 'a `- B1` under `#### Detail` inside `### Blockers` is counted (rework, not clean)')
  rt = await runScenario('bullet under a nested sub-heading (Important)', { review: { 'FIX2 spec': { text: { importants: 1, nested: 'Important', verdict: 'CLEAN' }, importants: 0 } } })
  row = rt.row('FIX2')
  assert(row && row.verdict === 'rework' && /Important bullet/.test(row.reason || ''), 'a `- I1` under `#### Detail` inside `### Important` is counted (rework, not clean)')
  // item 2: ACCEPT-WITH-FINDINGS with no Important bullet is not clean
  rt = await runScenario('ACCEPT-WITH-FINDINGS without an Important', { review: { 'FIX1 security': { text: { verdict: 'ACCEPT-WITH-FINDINGS' } } } })
  row = rt.row('FIX1')
  assert(row && row.verdict === 'rework' && /ACCEPT-WITH-FINDINGS with no Important/.test(row.reason || ''), 'Verdict ACCEPT-WITH-FINDINGS with no Important bullet is `rework` (review-stamp.sh refuses it too)')
  // item 3: the heading-prefix rule (`### Important findings` still counts)
  rt = await runScenario('heading prefix', { review: { 'FIX2 correctness': { text: { importants: 1, impHeading: '### Important findings', bold: true, verdict: 'CLEAN' }, importants: 0 } } })
  row = rt.row('FIX2')
  assert(row && row.verdict === 'rework' && /1 Important bullet\(s\) counted/.test(row.reason || ''), '`### Important findings` with `- **I1** x` and importants: 0 is `rework` (the heading-prefix rule)')
  // item 5: an unvalidated impl.outcome never reaches the row text
  const HOSTILE_OUTCOME = 'gave up; $(touch /tmp/pwn2)'
  rt = await runScenario('hostile outcome', { impl: { FIX1: { branch: 'worktree-agent-fix1', head: SHA.FIX1, outcome: HOSTILE_OUTCOME } } })
  row = rt.row('FIX1')
  assert(row && row.verdict === 'stuck' && /an unknown outcome/.test(row.reason || ''), 'an outcome other than done / stuck is reported as `an unknown outcome`')
  assert(!JSON.stringify(rt.result).includes('touch /tmp/pwn2') && rt.logs.every(l => !l.includes('touch /tmp/pwn2')), 'the hostile outcome text reaches no row and no log')
  rt = await runScenario('stuck outcome text', { impl: { FIX1: { branch: 'worktree-agent-fix1', head: SHA.FIX1, outcome: 'stuck' } } })
  assert(rt.row('FIX1') && /implementer reported stuck/.test(rt.row('FIX1').reason || ''), 'a `stuck` outcome is named as `stuck`')

  if (fail > 0) {
    console.log('swarm-wave-harness: ' + fail + ' failure(s)')
    process.exit(1)
  }
  console.log('swarm-wave-harness: ok')
}

main().catch(e => {
  bad('harness crashed: ' + (e && e.stack || e))
  process.exit(1)
})
