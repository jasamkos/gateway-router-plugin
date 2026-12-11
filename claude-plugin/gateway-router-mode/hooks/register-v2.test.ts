import { expect, test } from 'claude-code/testing'

import { MODE_FILE, MODES_V2, PUSH_REVIEW_OFF, PUSH_REVIEW_ON, REVIEW_FILE } from './mode-core'
import { project, type Test } from './test-project'

const NOTE = 'A ledger is active. Picking another mode asks before it closes the ledger.'
const ASK = "A ledger is active in mode build: g, 0 of 1 tasks done. Switching to direct closes it for every session that reads the checkout's pointer; the ledger file stays. To go ahead: /gateway-mode direct --close"
const CLOSED = "The ledger is closed for every session that reads the checkout's pointer (0 of 1 tasks done). Its file stays: to continue it, pick build again and ask the session to resume the ledger on its brief."
const V2 = '{"version":2,"defaultMode":"direct","review":"off","models":{"main":"claude-haiku"}}'
const PANE = {
  plugin: 'gateway-router-mode',
  component: 'Pane',
  requestId: 'gateway-mode',
  surface: 'terminal',
  props: { title: 'Gateway mode', isFocused: false, bodyColumns: 80, placement: 'dock', scroll: { offset: 0, bodyRows: 40 }, view: {} },
} as const

const status = (p: { statuses: string[] }) => p.statuses.at(-1)
const prompt = async ($: Test[0], p: { context: () => string }) => {
  await $.prompt.submit({ text: 'go' } as never)
  return p.context()
}

test('status line reads the config defaults when no file is there', async ($, on) => {
  const p = await project($, on, { '.claude/gateway-router.json': V2 })
  expect(status(p)).toBe('mode: direct, review: off')
  expect(p.writes).toEqual([])
})

test('status line adds gates off from the config', async ($, on) => {
  const p = await project($, on, { '.claude/gateway-router.json': V2.replace('"models"', '"gates":"off","models"') })
  expect(status(p)).toBe('mode: direct, review: off, gates off')
})

const LEDGER = { '.claude/briefs/ACTIVE': '.claude/briefs/b.ledger.json\n' }
const ledger = (mode: string, status = 'doing') => JSON.stringify({ mode, goal: 'g', tasks: [{ id: 'T1', status }] })
const BASE = { '.claude/gateway-router.json': V2 }
const BAD_MODE = 'mode: unreadable (.claude/briefs/MODE), gates strict, review: off'
const ACTIVE_POINTER = 'mode: unreadable (active ledger pointer .claude/briefs/ACTIVE), gates strict, review: off'
const STATUS_CASES: [string, () => Record<string, string>, string][] = [
  ['MODE and REVIEW files win over the config', () => ({ ...BASE, [MODE_FILE]: 'build\n', [REVIEW_FILE]: 'on\n' }), 'mode: build, review: on'],
  ['an empty MODE is auto', () => ({ ...BASE, [MODE_FILE]: '' }), 'mode: auto, review: off'],
  ['defaultMode auto shows auto', () => ({ '.claude/gateway-router.json': V2.replace('"direct"', '"auto"') }), 'mode: auto, review: off'],
  ['a MODE with other text is said plainly', () => ({ ...BASE, [MODE_FILE]: 'bogus\n' }), BAD_MODE],
  ['a MODE over 64 bytes is said plainly', () => ({ ...BASE, [MODE_FILE]: 'a'.repeat(65) }), BAD_MODE],
  ['a bad REVIEW is said plainly', () => ({ ...BASE, [REVIEW_FILE]: 'maybe' }), 'mode: direct, review: unreadable (.claude/briefs/REVIEW), push review on'],
  ['an ACTIVE pointer to nothing is strict', () => ({ ...BASE, ...LEDGER }), ACTIVE_POINTER],
  ['an unreadable ledger is strict', () => ({ ...BASE, ...LEDGER, '.claude/briefs/b.ledger.json': '{nope' }), ACTIVE_POINTER],
  ['a ledger with an unknown mode is strict', () => ({ ...BASE, ...LEDGER, '.claude/briefs/b.ledger.json': ledger('loop') }), ACTIVE_POINTER],
]
for (const [name, files, expected] of STATUS_CASES) {
  test(`status line: ${name}`, async ($, on) => {
    const p = await project($, on, files())
    expect(status(p)).toBe(expected)
    expect(p.writes).toEqual([])
  })
}

test('the prompt line carries the mode flow and the review rule, read fresh each time', async ($, on) => {
  const p = await project($, on, { '.claude/gateway-router.json': V2 })
  const first = await prompt($, p)
  expect(first).toContain(
    'Do the work yourself in this session: read, edit and run the tests. Use subagents only for work that would flood this context.',
  )
  expect(first).toContain('Gateway-router mode: direct.')
  expect(first).toContain('Review is off. ' + PUSH_REVIEW_OFF)
  p.files[REVIEW_FILE] = 'on\n'
  p.files[MODE_FILE] = 'quick\n'
  const second = await prompt($, p)
  expect(second).toContain('Gateway-router mode: quick.')
  expect(second).toContain('Review is on. ' + PUSH_REVIEW_ON)
  expect(PUSH_REVIEW_ON).toBe(
    "Before git push or gh pr create, dispatch cross-reviewer on the branch diff with a line 'Push-Review: yes' in its prompt.",
  )
  expect(status(p)).toBe('mode: quick, review: on')
})

test('the prompt line for a bad MODE tells the session', async ($, on) => {
  const p = await project($, on, { '.claude/gateway-router.json': V2, [MODE_FILE]: 'x', [REVIEW_FILE]: 'y' })
  const text = await prompt($, p)
  expect(text).toContain('Gateway-router mode: unreadable (.claude/briefs/MODE), gates strict.')
  expect(text).toContain('Review is unreadable (.claude/briefs/REVIEW), treated as on. ' + PUSH_REVIEW_ON)
})

test('/gateway-mode and /gateway-review write exact file content', async ($, on) => {
  const p = await project($, on, { '.claude/gateway-router.json': V2 })
  expect(await $.command.run({ command: 'gateway-mode', args: 'research' } as never)).toEqual({ text: 'Mode set to research.' })
  expect(p.files[MODE_FILE]).toBe('research\n')
  expect(status(p)).toBe('mode: research, review: off')
  expect(await $.command.run({ command: 'gateway-mode', args: 'auto' } as never)).toEqual({ text: 'Mode set to auto.' })
  expect(p.files[MODE_FILE]).toBe('auto\n')
  expect(await $.command.run({ command: 'gateway-review', args: 'on' } as never)).toEqual({ text: 'Review set to on.' })
  expect(p.files[REVIEW_FILE]).toBe('on\n')
  expect(await $.command.run({ command: 'gateway-review', args: '' } as never)).toEqual({ text: 'Review is on.' })
  expect(await $.command.run({ command: 'gateway-review', args: 'maybe' } as never)).toEqual({ text: 'Unknown value "maybe". Use on or off.' })
  expect(await $.command.run({ command: 'gateway-mode', args: 'loop' } as never)).toEqual({
    text: 'Unknown mode "loop". Pick one of: auto, direct, quick, design, build, research.',
  })
  expect(p.writes).toEqual([MODE_FILE, MODE_FILE, REVIEW_FILE])
})


test('an active ledger sets the mode, a pick of another mode asks first, and --close closes it without a terminal', async ($, on) => {
  const p = await project($, on, {
    '.claude/gateway-router.json': V2,
    [MODE_FILE]: 'quick\n',
    ...LEDGER,
    '.claude/briefs/b.ledger.json': ledger('build'),
  })
  expect(status(p)).toBe('mode: build, review: off')
  expect(await $.command.run({ command: 'gateway-mode', args: 'build' } as never)).toEqual({ text: 'Mode set to build.' })
  expect(p.files['.claude/briefs/ACTIVE']).toBe('.claude/briefs/b.ledger.json\n')
  expect(await $.command.run({ command: 'gateway-mode', args: 'direct' } as never)).toEqual({ text: ASK })
  expect(await $.command.run({ command: 'gateway-mode', args: 'direct --yes' } as never)).toEqual({ text: 'Unknown mode "direct --yes". Pick one of: auto, direct, quick, design, build, research.' })
  expect(p.files['.claude/briefs/ACTIVE']).toBe('.claude/briefs/b.ledger.json\n')
  expect(p.files[MODE_FILE]).toBe('build\n')
  expect(status(p)).toBe('mode: build, review: off')
  expect(await $.command.run({ command: 'gateway-mode', args: 'direct --close' } as never)).toEqual({ text: `Mode set to direct. ${CLOSED}` })
  expect(p.files['.claude/briefs/ACTIVE']).toBe('')
  expect(p.files[MODE_FILE]).toBe('direct\n')
  expect(p.files['.claude/briefs/b.ledger.json']).toBe(ledger('build'))
  expect(status(p)).toBe('mode: direct, review: off')
  expect(await prompt($, p)).toContain('Gateway-router mode: direct.')
  expect(await $.command.run({ command: 'gateway-review', args: 'on' } as never)).toEqual({ text: 'Review set to on.' })
})

test('a pick clears a pointer to an unreadable ledger, and the ledger file stays', async ($, on) => {
  const p = await project($, on, { ...BASE, ...LEDGER, '.claude/briefs/b.ledger.json': '{nope' })
  expect(await $.command.run({ command: 'gateway-mode', args: 'quick' } as never)).toEqual({
    text: "Mode set to quick. The pointer led to no readable ledger and is cleared for every session that reads the checkout's pointer. No ledger file was deleted.",
  })
  expect(p.files['.claude/briefs/ACTIVE']).toBe('')
  expect(p.files['.claude/briefs/b.ledger.json']).toBe('{nope')
  expect(status(p)).toBe('mode: quick, review: off')
})

test('a failed write changes nothing and says so', async ($, on) => {
  const p = await project($, on, { '.claude/gateway-router.json': V2, [MODE_FILE]: 'quick\n' }, true)
  const reply = await $.command.run({ command: 'gateway-mode', args: 'build' } as never)
  expect(JSON.stringify(reply)).toContain('Could not write .claude/briefs/MODE:')
  expect(JSON.stringify(reply)).toContain('Nothing changed.')
  expect(status(p)).toBe('mode: write failed (.claude/briefs/MODE), nothing changed')
  expect(p.files[MODE_FILE]).toBe('quick\n')
  const review = await $.command.run({ command: 'gateway-review', args: 'on' } as never)
  expect(JSON.stringify(review)).toContain('Could not write .claude/briefs/REVIEW:')
  expect(status(p)).toBe('review: write failed (.claude/briefs/REVIEW), nothing changed')
  expect(p.files[REVIEW_FILE]).toBeUndefined()
})

const BLOCKED = { ...BASE, [MODE_FILE]: 'direct\n', ...LEDGER, '.claude/briefs/b.ledger.json': ledger('design', 'blocked') }
for (const [name, files, opened] of [
  ['MODE is absent', () => BASE, ['gateway-mode']],
  ['MODE is there and nothing waits', () => ({ ...BASE, [MODE_FILE]: 'direct\n' }), []],
  ['a ledger task is blocked', () => BLOCKED, ['gateway-mode']],
] as const) {
  test(`the pane opens unasked when ${name}, and v2 writes nothing at start`, async ($, on) => {
    const p = await project($, on, files())
    expect(p.opened).toEqual(opened)
    expect(p.writes).toEqual([])
  })
}

test('the pane offers direct first, auto and the review toggle, and a press writes the file', async ($, on) => {
  const p = await project($, on, { '.claude/gateway-router.json': V2 })
  const ui = await $.ui.mount(PANE as never)
  const keys = (await ui.findAll({ type: 'Button' })).map(b => b.key)
  expect(keys).toEqual(['mode-direct', 'mode-quick', 'mode-design', 'mode-build', 'mode-research', 'mode-auto', 'review'])
  expect((await ui.find({ key: 'review' }))?.text).toBe('review: off (press to turn on)')
  expect((await ui.find({ key: 'mode-direct' }))?.text).toBe('direct (current)')
  await ui.press({ key: 'mode-build' })
  expect(p.files[MODE_FILE]).toBe('build\n')
  expect((await ui.find({ key: 'mode-build' }))?.text).toBe('build (current)')
  await ui.press({ key: 'review' })
  expect(p.files[REVIEW_FILE]).toBe('on\n')
  expect((await ui.find({ key: 'review' }))?.text).toBe('review: on (press to turn off)')
  await ui.unmount()
})

test('with a ledger active the pane offers every mode and says what another pick does', async ($, on) => {
  await project($, on, { '.claude/gateway-router.json': V2, ...LEDGER, '.claude/briefs/b.ledger.json': ledger('design') })
  const ui = await $.ui.mount(PANE as never)
  expect((await ui.findAll({ type: 'Button' })).map(b => b.key)).toEqual(['mode-direct', 'mode-quick', 'mode-design', 'mode-build', 'mode-research', 'mode-auto', 'review'])
  expect((await ui.find({ type: 'Text', text: NOTE }))?.text).toBe(NOTE)
  await ui.unmount()
})

test('a failed press shows the error in the pane', async ($, on) => {
  await project($, on, { '.claude/gateway-router.json': V2 }, true)
  const ui = await $.ui.mount(PANE as never)
  await ui.press({ key: 'mode-quick' })
  expect((await ui.find({ type: 'Text', text: /Could not write/ }))?.text).toMatch(/^Could not write .claude\/briefs\/MODE: .*Nothing changed\.$/)
  await ui.unmount()
})

test('the pane says a bad MODE plainly and still offers every mode to fix it', async ($, on) => {
  await project($, on, { '.claude/gateway-router.json': V2, [MODE_FILE]: 'zzz' })
  const ui = await $.ui.mount(PANE as never)
  const line = 'mode: unreadable (.claude/briefs/MODE), gates strict, review: off'
  expect((await ui.find({ type: 'Text', text: line }))?.text).toBe(line)
  expect(await ui.findAll({ type: 'Button' })).toHaveLength(7)
  await ui.unmount()
})

test('version 1 routed keeps four modes, no direct, no review toggle', async ($, on) => {
  const p = await project($, on, { '.claude/gateway-router.json': '{"version":1,"profile":"routed","models":{"main":"claude-haiku"}}' })
  expect(status(p)).toBe('mode: auto')
  const ui = await $.ui.mount(PANE as never)
  expect(await ui.findAll({ type: 'Button' })).toHaveLength(5)
  expect(await ui.find({ key: 'review' })).toBeUndefined()
  await ui.unmount()
  expect(JSON.stringify(await $.command.run({ command: 'gateway-review', args: 'on' } as never))).toContain('version 2')
  expect(await $.command.run({ command: 'gateway-mode', args: 'direct' } as never)).toEqual({
    text: 'Unknown mode "direct". Pick one of: auto, quick, design, build, research.',
  })
})

// Per session: each Claude Code session keeps its own choices, so two chats in one checkout differ.
const OWN = '.claude/briefs/sessions/S1'

test('with a session id a pick writes the session own files, never the checkout ones', async ($, on) => {
  const p = await project($, on, { ...BASE }, false, 'S1')
  expect(await $.command.run({ command: 'gateway-mode', args: 'quick' } as never)).toEqual({ text: 'Mode set to quick.' })
  expect(await $.command.run({ command: 'gateway-review', args: 'on' } as never)).toEqual({ text: 'Review set to on.' })
  expect(p.writes).toEqual([`${OWN}/MODE`, `${OWN}/REVIEW`])
  expect(p.files[MODE_FILE]).toBeUndefined()
  expect(status(p)).toBe('mode: quick, review: on')
})

test('a session without its own file reads the checkout one, and its own file wins once there', async ($, on) => {
  const p = await project($, on, { ...BASE, [MODE_FILE]: 'build\n' }, false, 'S1')
  expect(status(p)).toBe('mode: build, review: off')
  await $.command.run({ command: 'gateway-mode', args: 'direct' } as never)
  expect(p.files[MODE_FILE]).toBe('build\n')
  expect(await prompt($, p)).toContain('Gateway-router mode: direct.')
})

test('another session ledger does not lock this session', async ($, on) => {
  const p = await project(
    $,
    on,
    { ...BASE, '.claude/briefs/sessions/S2/ACTIVE': '.claude/briefs/b.ledger.json\n', '.claude/briefs/b.ledger.json': ledger('build') },
    false,
    'S1',
  )
  expect(status(p)).toBe('mode: direct, review: off')
  expect(await $.command.run({ command: 'gateway-mode', args: 'quick' } as never)).toEqual({ text: 'Mode set to quick.' })
})

test('a session on the checkout ledger leaves it with a pointer of its own, and the checkout pointer stays', async ($, on) => {
  const p = await project($, on, { ...BASE, ...LEDGER, '.claude/briefs/b.ledger.json': ledger('build', 'done') }, false, 'S1')
  expect(status(p)).toBe('mode: build, review: off')
  expect(await $.command.run({ command: 'gateway-mode', args: 'quick' } as never)).toEqual({
    text: 'A ledger is active in mode build: g, 1 of 1 tasks done. Switching to quick closes it; the ledger file stays. To go ahead: /gateway-mode quick --close',
  })
  expect(await $.command.run({ command: 'gateway-mode', args: 'quick --close' } as never)).toEqual({ text: `Mode set to quick. ${CLOSED.replace('0 of 1', '1 of 1').replace(" for every session that reads the checkout's pointer", '')}` })
  expect(p.files[`${OWN}/ACTIVE`]).toBe('')
  expect(p.files[`${OWN}/MODE`]).toBe('quick\n')
  expect(p.files['.claude/briefs/ACTIVE']).toBe('.claude/briefs/b.ledger.json\n')
  expect(status(p)).toBe('mode: quick, review: off')
})

test('a pick whose pointer write fails says the mode is saved and the ledger still active', async ($, on) => {
  const p = await project($, on, { ...BASE, ...LEDGER, '.claude/briefs/b.ledger.json': ledger('build') }, '.claude/briefs/ACTIVE')
  expect(await $.command.run({ command: 'gateway-mode', args: 'quick --close' } as never)).toEqual({
    text: 'Mode saved as quick, but could not write .claude/briefs/ACTIVE: gateway-router-mode: $.fs.write: EACCES. The ledger is still active and sets the mode until it is closed.',
  })
  expect(p.files['.claude/briefs/ACTIVE']).toBe('.claude/briefs/b.ledger.json\n')
  expect(status(p)).toBe('mode: build, review: off')
})

test('a ledger whose task list is no list is unreadable, and a pick clears its pointer', async ($, on) => {
  const p = await project($, on, { ...BASE, ...LEDGER, '.claude/briefs/b.ledger.json': '{"mode":"design","tasks":{}}' })
  expect(status(p)).toBe(ACTIVE_POINTER)
  expect(await $.command.run({ command: 'gateway-mode', args: 'direct' } as never)).toEqual({
    text: "Mode set to direct. The pointer led to no readable ledger and is cleared for every session that reads the checkout's pointer. No ledger file was deleted.",
  })
  expect(p.files['.claude/briefs/b.ledger.json']).toBe('{"mode":"design","tasks":{}}')
  expect(p.files['.claude/briefs/ACTIVE']).toBe('')
})

test('a press in the pane on another mode asks, keeps the ledger on no, and closes it on yes', async ($, on) => {
  const tasks = [null, [], {}, { id: 'T1', status: 'done' }, { id: 'T2', status: 'doing', goal: 'wire it' }]
  const p = await project($, on, { ...BASE, ...LEDGER, '.claude/briefs/b.ledger.json': JSON.stringify({ mode: 'build', goal: 'g', tasks }) })
  const ui = await $.ui.mount(PANE as never)
  expect((await ui.find({ type: 'Text', text: '1 of 2 tasks done' }))?.text).toBe('1 of 2 tasks done')
  expect((await ui.find({ type: 'Text', text: 'T2 [doing] wire it' }))?.text).toBe('T2 [doing] wire it')
  expect(await ui.find({ key: 'confirm-switch' })).toBeFalsy()
  await ui.press({ key: 'mode-quick' })
  const question = "Switching to quick closes this ledger for every session that reads the checkout's pointer (1 of 2 tasks done); the ledger file stays."
  expect((await ui.find({ type: 'Text', text: question }))?.text).toBe(question)
  expect((await ui.find({ key: 'confirm-switch' }))?.text).toBe('Close the ledger and switch to quick')
  expect(p.writes).toEqual([])
  await ui.press({ key: 'keep-ledger' })
  expect(await ui.find({ key: 'confirm-switch' })).toBeFalsy()
  expect(p.writes).toEqual([])
  await ui.press({ key: 'mode-quick' })
  await ui.press({ key: 'confirm-switch' })
  expect(p.files['.claude/briefs/ACTIVE']).toBe('')
  expect(p.files[MODE_FILE]).toBe('quick\n')
  const said = "The ledger is closed for every session that reads the checkout's pointer (1 of 2 tasks done). Its file stays, but it holds entries that are no tasks: repair it before resuming."
  expect((await ui.find({ type: 'Text', text: said }))?.text).toBe(said)
  expect(await ui.find({ key: 'confirm-switch' })).toBeFalsy()
  await ui.press({ key: 'mode-direct' })
  expect(await ui.find({ type: 'Text', text: said })).toBeFalsy()
  await ui.unmount()
})

test('a pick clears a pointer that leads to no readable ledger', async ($, on) => {
  const p = await project($, on, { ...BASE, ...LEDGER })
  expect(status(p)).toBe(ACTIVE_POINTER)
  expect(await $.command.run({ command: 'gateway-mode', args: 'direct' } as never)).toEqual({ text: "Mode set to direct. The pointer led to no readable ledger and is cleared for every session that reads the checkout's pointer. No ledger file was deleted." })
  expect(p.files['.claude/briefs/ACTIVE']).toBe('')
  expect(status(p)).toBe('mode: direct, review: off')
})

test('the session own ledger sets its mode, and a broken pointer names the session file', async ($, on) => {
  const p = await project($, on, { ...BASE, [`${OWN}/ACTIVE`]: '.claude/briefs/b.ledger.json\n', '.claude/briefs/b.ledger.json': ledger('build') }, false, 'S1')
  expect(status(p)).toBe('mode: build, review: off')
  p.files['.claude/briefs/b.ledger.json'] = '{nope'
  await $.prompt.submit({ text: 'go' } as never)
  expect(status(p)).toBe(`mode: unreadable (active ledger pointer ${OWN}/ACTIVE), gates strict, review: off`)
})

test('a session id unsafe in a path is not used', async ($, on) => {
  const p = await project($, on, { ...BASE }, false, '../x')
  await $.command.run({ command: 'gateway-mode', args: 'quick' } as never)
  expect(p.writes).toEqual([MODE_FILE])
})

test('the pane reads and writes under the project root, not where the session runs', async ($, on) => {
  const p = await project($, on, { ...BASE }, false, 'S1', '/work/repo/')
  expect(status(p)).toBe('mode: direct, review: off')
  await $.command.run({ command: 'gateway-mode', args: 'quick' } as never)
  await $.command.run({ command: 'gateway-review', args: 'on' } as never)
  expect(p.rawWrites).toEqual([`/work/repo/${OWN}/MODE`, `/work/repo/${OWN}/REVIEW`])
})

test('a command redraws the open pane without a press', async ($, on) => {
  await project($, on, { ...BASE }, false, 'S1')
  const ui = await $.ui.mount(PANE as never)
  expect((await ui.find({ key: 'mode-direct' }))?.text).toBe('direct (current)')
  await $.command.run({ command: 'gateway-mode', args: 'quick' } as never)
  expect((await ui.find({ key: 'mode-quick' }))?.text).toBe('quick (current)')
  expect((await ui.find({ key: 'review' }))?.text).toBe('review: off (press to turn on)')
  await $.command.run({ command: 'gateway-review', args: 'on' } as never)
  expect((await ui.find({ key: 'review' }))?.text).toBe('review: on (press to turn off)')
  await ui.unmount()
})

// limit-router: the plan's usage, mirrored into the project by the core's status line.
const usageText = (pct: number, ageS = 0) => {
  const nowS = Math.floor(Date.now() / 1000)
  return JSON.stringify({ claude: { five_hour: { pct, resets_at: nowS + 7200 }, seven_day: { pct: 20, resets_at: nowS + 400000 }, ts: nowS - ageS } })
}
const V2_CODEX = '{"version":2,"defaultMode":"direct","review":"off","models":{"main":"claude-haiku"},"providers":{"codex":{"approved":true}}}'

test('no usage reported: the status line and the prompt carry no budget', async ($, on) => {
  const p = await project($, on, { '.claude/gateway-router.json': V2 })
  expect(await prompt($, p)).not.toContain('Budget:')
  expect(status(p)).toBe('mode: direct, review: off')
})

test('the prompt and the status line carry the budget, read fresh each time', async ($, on) => {
  const p = await project($, on, { '.claude/gateway-router.json': V2_CODEX, '.claude/briefs/USAGE.json': usageText(40) })
  const first = await prompt($, p)
  expect(first).toContain('Budget: Claude ok, 40% of 5h')
  expect(first).toContain('20% of week')
  expect(first).toContain('Codex is approved: node .claude/ledger.mjs plan-budget shows the split.')
  expect(status(p)).toBe('mode: direct, review: off, budget: ok')
  p.files['.claude/briefs/USAGE.json'] = usageText(90)
  const second = await prompt($, p)
  expect(second).toContain('Budget: Claude low, 90% of 5h')
  expect(second).toContain('Checkpoint the ledger now')
  expect(status(p)).toBe('mode: direct, review: off, budget: low')
})

test('an old usage report reads as unknown, and Codex not approved is said', async ($, on) => {
  const p = await project($, on, { '.claude/gateway-router.json': V2, '.claude/briefs/USAGE.json': usageText(40, 3600) })
  const text = await prompt($, p)
  expect(text).toContain('Budget: Claude unknown')
  expect(text).toContain('Codex is not approved.')
})

test('a usage file that is not JSON is ignored', async ($, on) => {
  const p = await project($, on, { '.claude/gateway-router.json': V2, '.claude/briefs/USAGE.json': '{oops' })
  expect(await prompt($, p)).not.toContain('Budget:')
})
