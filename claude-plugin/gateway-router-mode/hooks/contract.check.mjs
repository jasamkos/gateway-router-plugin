// Contract with the core plugin, run by node (the engine's test runner cannot spawn processes or touch real files):
//   node --test claude-plugin/gateway-router-mode/hooks/contract.check.mjs
// It writes what the pane writes into a real directory and runs the core edit gate from a subdirectory.
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { mkdirSync, mkdtempSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath, pathToFileURL } from 'node:url'

import { ACTIVE_FILE, MODE_FILE, MODES_V2, REVIEW_FILE, SESSIONS_DIR, TASK_MODES, choiceFileText, resolveState, sessionFiles, statusText } from './mode-core.ts'

const CORE = join(dirname(fileURLToPath(import.meta.url)), '../../gateway-router/hooks')
const CONFIG = '{"version":2,"defaultMode":"direct","review":"off","models":{"main":"claude-haiku"}}'

test('mode names and file names match the core plugin', async () => {
  const core = await import(pathToFileURL(join(CORE, 'common.mjs')).href)
  assert.deepEqual(TASK_MODES, core.TASK_MODES)
  assert.deepEqual(MODES_V2.map(m => m.id), core.TASK_MODES)
  assert.equal(MODE_FILE, core.MODE_FILE)
  assert.equal(REVIEW_FILE, core.REVIEW_FILE)
})

// The pane reads a choice as the core does: the same inputs must give the strict reading on both sides.
const V2 = { version: 2, defaultMode: 'direct', review: 'off' }
const absent = { kind: 'absent' }
const state = (over) => resolveState({ config: V2, mode: absent, review: absent, active: absent, ledger: null, ...over })

test('a MODE file that says "absent" is invalid text, not a missing file', () =>
  assert.equal(statusText(state({ mode: { kind: 'ok', text: 'absent' } })), 'mode: unreadable (.claude/briefs/MODE), gates strict, review: off'))
test('the size limit counts bytes', () =>
  assert.equal(state({ mode: { kind: 'ok', text: 'direct' + ' '.repeat(20) + String.fromCharCode(228).repeat(20) } }).modeProblem, MODE_FILE))
test('a version 2 config that carries a profile is unreadable', () =>
  assert.equal(
    statusText(resolveState({ config: { ...V2, profile: 'solo' }, mode: absent, review: absent, active: absent, ledger: null })),
    'mode: unreadable (.claude/gateway-router.json), gates strict, review: unreadable (.claude/gateway-router.json), push review on',
  ))

test('a config with a start mode the hooks reject is unreadable, whatever the choice files say', () =>
  assert.equal(
    statusText(resolveState({ config: { ...V2, defaultMode: 'quick' }, mode: { kind: 'ok', text: 'direct' }, review: { kind: 'ok', text: 'off' }, active: absent, ledger: null })),
    'mode: unreadable (.claude/gateway-router.json), gates strict, review: unreadable (.claude/gateway-router.json), push review on',
  ))
const pointed = (pointer, ledger) => state({ active: { kind: 'ok', text: pointer }, ledger: { kind: 'ok', text: JSON.stringify(ledger) } })
test('only a ledger file in a ledger mode locks the mode', () => {
  assert.equal(pointed('.claude/briefs/a.ledger.json', { mode: 'build' }).lockedTo, 'build')
  assert.equal(pointed('.claude/briefs/a.ledger.json', { mode: 'direct' }).modeProblem, 'active ledger pointer .claude/briefs/ACTIVE')
  assert.equal(pointed('.claude/briefs/notes.json', { mode: 'build' }).modeProblem, 'active ledger pointer .claude/briefs/ACTIVE')
})
test('the pane writes a pick as its name and one newline', () => assert.equal(choiceFileText('quick'), 'quick\n'))

function editExit(pick) {
  const dir = mkdtempSync(join(tmpdir(), 'gr-mode-'))
  const sub = join(dir, 'src', 'deep')
  mkdirSync(join(dir, '.claude', 'briefs'), { recursive: true })
  mkdirSync(sub, { recursive: true })
  writeFileSync(join(dir, '.claude', 'gateway-router.json'), CONFIG)
  writeFileSync(join(dir, MODE_FILE), choiceFileText(pick))
  const input = { hook_event_name: 'PreToolUse', tool_name: 'Edit', tool_input: { file_path: join(dir, 'src', 'a.ts') }, cwd: sub }
  const env = { ...process.env, CLAUDE_PROJECT_DIR: dir, CLAUDE_CONFIG_DIR: join(dir, 'nouser') }
  delete env.GATEWAY_ROUTER_GATES
  return spawnSync('node', [join(CORE, 'main-loop-edit-gate.mjs')], { cwd: sub, env, input: JSON.stringify(input) }).status
}

test('the core edit gate lets a code edit through after direct', () => assert.equal(editExit('direct'), 0))
test('the core edit gate blocks a code edit after quick', () => assert.equal(editExit('quick'), 2))

test('session file names match the core plugin', async () => {
  const core = await import(pathToFileURL(join(CORE, 'common.mjs')).href)
  assert.equal(SESSIONS_DIR, core.SESSIONS_DIR)
  assert.equal(ACTIVE_FILE, core.ACTIVE_FILE)
  assert.deepEqual(sessionFiles('S1'), { mode: `${core.sessionDir('S1')}/MODE`, review: `${core.sessionDir('S1')}/REVIEW`, active: `${core.sessionDir('S1')}/ACTIVE` })
})

// A pick the pane writes for one session reaches the core gate for that session only.
function sessionEditExit(sid) {
  const dir = mkdtempSync(join(tmpdir(), 'gr-mode-'))
  mkdirSync(join(dir, sessionFiles('S1').mode, '..'), { recursive: true })
  writeFileSync(join(dir, '.claude', 'gateway-router.json'), CONFIG)
  writeFileSync(join(dir, sessionFiles('S1').mode), choiceFileText('quick'))
  const input = { session_id: sid, hook_event_name: 'PreToolUse', tool_name: 'Edit', tool_input: { file_path: join(dir, 'a.ts') }, cwd: dir }
  const env = { ...process.env, CLAUDE_PROJECT_DIR: dir, CLAUDE_CONFIG_DIR: join(dir, 'nouser') }
  delete env.GATEWAY_ROUTER_GATES
  delete env.CLAUDE_CODE_SESSION_ID
  return spawnSync('node', [join(CORE, 'main-loop-edit-gate.mjs')], { cwd: dir, env, input: JSON.stringify(input) }).status
}

test('the core edit gate reads the pick of the session it runs for', () => {
  assert.equal(sessionEditExit('S1'), 2)
  assert.equal(sessionEditExit('S2'), 0)
})

// limit-router: the pane judges the plan's usage as the core does.
test('budget thresholds and the usage mirror match the core', async () => {
  const core = await import(pathToFileURL(join(CORE, 'budget.mjs')).href)
  const { BUDGET_DEFAULTS, USAGE_FILE } = await import('./mode-core.ts')
  assert.deepEqual(BUDGET_DEFAULTS, core.DEFAULT_BUDGET)
  assert.equal(USAGE_FILE, core.PROJECT_MIRROR)
})
test('the pane reads the same level from the same usage as the core', async () => {
  const core = await import(pathToFileURL(join(CORE, 'budget.mjs')).href)
  const core_ = core
  const nowS = Math.floor(Date.now() / 1000)
  for (const pct of [10, 70, 86, 99]) {
    const claude = { five_hour: { pct, resets_at: nowS + 7200 }, seven_day: { pct: 5, resets_at: nowS + 400000 }, ts: nowS }
    const pane = state({ usage: { kind: 'ok', text: JSON.stringify({ claude }) } }).budget.level
    assert.equal(pane, core.levelOf(claude, core.budgetSettings(V2)).level, `at ${pct}%`)
  }
  assert.equal(state({}).budget, null)
  // An exhausted mark: ended by a 5-hour reset after it (the week tight), kept by one before it (out of date),
  // kept by one still ahead. Each must read the same in the pane and the core.
  const marks = [
    { five_hour: { pct: 99, resets_at: nowS - 60 }, seven_day: { pct: 82, resets_at: nowS + 400000 }, ts: nowS - 3600, exhausted: true },
    { five_hour: { pct: 40, resets_at: nowS - 7200 }, seven_day: { pct: 20, resets_at: nowS + 400000 }, ts: nowS - 60, exhausted: true },
    { five_hour: { pct: 99, resets_at: nowS + 600 }, seven_day: { pct: 20, resets_at: nowS + 400000 }, ts: nowS - 60, exhausted: true },
  ]
  const expected = ['tight', 'exhausted', 'exhausted']
  marks.forEach((claude, i) => {
    const pane = state({ usage: { kind: 'ok', text: JSON.stringify({ claude }) } }).budget.level
    const core = core_.levelOf(claude, core_.budgetSettings(V2)).level
    assert.equal(core, expected[i], `core, mark ${i}`)
    assert.equal(pane, core, `pane, mark ${i}`)
  })
})
